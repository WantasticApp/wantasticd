package exitnode

import (
	"bufio"
	"fmt"
	"net/netip"
	"strconv"
	"strings"
)

// DarwinDefaultGatewayCmd asks for the default route entry. "default" means
// destination 0.0.0.0 with mask 0, an exact lookup that the 0/1 + 128/1
// split routes do not shadow.
func DarwinDefaultGatewayCmd() Cmd {
	return Cmd{Name: "/sbin/route", Args: []string{"-n", "get", "default"}}
}

// ParseDarwinRouteGet parses `route -n get default`.
func ParseDarwinRouteGet(out string) (Gateway, error) {
	var gw Gateway
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimSpace(line)
		if v, ok := strings.CutPrefix(line, "interface:"); ok {
			gw.Interface = strings.TrimSpace(v)
		}
		if v, ok := strings.CutPrefix(line, "gateway:"); ok {
			if a, err := netip.ParseAddr(strings.TrimSpace(v)); err == nil {
				gw.Addr = a
			}
		}
	}
	if gw.Interface == "" {
		return gw, fmt.Errorf("no default route")
	}
	return gw, nil
}

// ParseLinuxProcRoute picks the lowest-metric IPv4 default route from
// /proc/net/route, ignoring the tunnel interface.
func ParseLinuxProcRoute(data, tun string) (Gateway, error) {
	best := -1
	var gw Gateway
	sc := bufio.NewScanner(strings.NewReader(data))
	sc.Scan() // header
	for sc.Scan() {
		f := strings.Fields(sc.Text())
		if len(f) < 8 || f[1] != "00000000" || f[7] != "00000000" || f[0] == tun {
			continue
		}
		flags, _ := strconv.ParseUint(f[3], 16, 32)
		if flags&0x1 == 0 { // RTF_UP
			continue
		}
		metric, _ := strconv.Atoi(f[6])
		if best >= 0 && metric >= best {
			continue
		}
		raw, err := strconv.ParseUint(f[2], 16, 32)
		if err != nil {
			continue
		}
		best = metric
		gw = Gateway{Interface: f[0]}
		if raw != 0 {
			gw.Addr = netip.AddrFrom4([4]byte{byte(raw), byte(raw >> 8), byte(raw >> 16), byte(raw >> 24)})
		}
	}
	if best < 0 {
		return Gateway{}, fmt.Errorf("no IPv4 default route")
	}
	return gw, nil
}

// WindowsDefaultGatewayCmd prints "ifIndex nexthop metric alias" for every
// IPv4 default route; metric is the effective one (route + interface).
func WindowsDefaultGatewayCmd() Cmd { return windowsDefaultGatewayCmd("IPv4", "0.0.0.0/0") }

func windowsDefaultGatewayCmd(family, prefix string) Cmd {
	return Cmd{Name: "powershell.exe", Args: []string{"-NoProfile", "-NonInteractive", "-Command",
		"Get-NetRoute -AddressFamily " + family + " -DestinationPrefix " + prefix + " -ErrorAction SilentlyContinue | ForEach-Object { $m = $_.RouteMetric; $i = Get-NetIPInterface -AddressFamily " + family + " -InterfaceIndex $_.ifIndex -ErrorAction SilentlyContinue; if ($i) { $m += $i.InterfaceMetric }; \"$($_.ifIndex) $($_.NextHop) $m $($_.InterfaceAlias)\" }"}}
}

// ParseWindowsGateway picks the lowest-metric default route from
// WindowsDefaultGatewayCmd output, ignoring the tunnel adapter: bypass routes
// pinned to the tunnel would loop the tunnel's own UDP into itself.
func ParseWindowsGateway(out, tun string) (Gateway, error) {
	return parseWindowsGateway(out, tun, false)
}

func parseWindowsGateway(out, tun string, ipv6 bool) (Gateway, error) {
	best := -1
	var gw Gateway
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(strings.TrimSpace(line))
		if len(f) < 3 {
			continue
		}
		idx, err := strconv.Atoi(f[0])
		if err != nil || idx <= 0 {
			continue
		}
		a, err := netip.ParseAddr(f[1])
		if err != nil || a.Is6() != ipv6 || a.IsUnspecified() {
			continue // on-link (0.0.0.0) default routes are VPN adapters, not a gateway
		}
		metric, err := strconv.Atoi(f[2])
		if err != nil {
			continue
		}
		alias := strings.Join(f[3:], " ")
		if tun != "" && strings.EqualFold(alias, tun) {
			continue
		}
		if best >= 0 && metric >= best {
			continue
		}
		best = metric
		gw = Gateway{IfIndex: idx, Addr: a, Interface: alias}
	}
	if best < 0 {
		return Gateway{}, fmt.Errorf("no IPv4 default route outside the tunnel")
	}
	return gw, nil
}

// DefaultGateway returns the current IPv4 default route outside the tunnel.
func DefaultGateway(h Host, tun string) (Gateway, error) {
	switch h.OS {
	case "darwin":
		out, err := h.Run(DarwinDefaultGatewayCmd())
		if err != nil {
			return Gateway{}, err
		}
		gw, err := ParseDarwinRouteGet(string(out))
		if err == nil && gw.Interface == tun {
			return Gateway{}, fmt.Errorf("default route points into the tunnel")
		}
		return gw, err
	case "linux":
		data, err := h.ReadFile("/proc/net/route")
		if err != nil {
			return Gateway{}, err
		}
		return ParseLinuxProcRoute(string(data), tun)
	case "windows":
		out, err := h.Run(WindowsDefaultGatewayCmd())
		if err != nil {
			return Gateway{}, err
		}
		return ParseWindowsGateway(string(out), tun)
	}
	return Gateway{}, fmt.Errorf("default gateway lookup not supported on %s", h.OS)
}

// DefaultGateway6 finds the physical route that keeps IPv6 P2P UDP outside the exit.
func DefaultGateway6(h Host, tun, preferred string) (Gateway, error) {
	switch h.OS {
	case "darwin":
		// A scoped Wi-Fi default can appear in the table even when route
		// get default returns no entry. Read the table the binder uses.
		out, err := h.Run(Cmd{Name: "/usr/sbin/netstat", Args: []string{"-rn", "-f", "inet6"}})
		if err != nil {
			return Gateway{}, err
		}
		for _, line := range strings.Split(string(out), "\n") {
			fields := strings.Fields(line)
			if len(fields) < 4 || fields[0] != "default" {
				continue
			}
			iface := fields[3]
			if iface == tun || strings.HasPrefix(iface, "utun") || strings.HasPrefix(iface, "ipsec") ||
				(preferred != "" && iface != preferred) {
				continue
			}
			addr, err := netip.ParseAddr(fields[1])
			if err == nil && addr.Is6() {
				if addr.IsLinkLocalUnicast() {
					addr = addr.WithZone(iface)
				}
				return Gateway{Interface: iface, Addr: addr}, nil
			}
		}
	case "linux":
		out, err := h.Run(Cmd{Name: "ip", Args: []string{"-6", "route", "show", "default"}})
		if err != nil {
			return Gateway{}, err
		}
		for _, line := range strings.Split(string(out), "\n") {
			fields := strings.Fields(line)
			var gw Gateway
			for i := 1; i+1 < len(fields); i++ {
				switch fields[i] {
				case "via":
					gw.Addr, _ = netip.ParseAddr(fields[i+1])
				case "dev":
					gw.Interface = fields[i+1]
				}
			}
			if gw.Interface != "" && gw.Interface != tun {
				return gw, nil
			}
		}
	case "windows":
		out, err := h.Run(windowsDefaultGatewayCmd("IPv6", "::/0"))
		if err != nil {
			return Gateway{}, err
		}
		return parseWindowsGateway(string(out), tun, true)
	}
	return Gateway{}, fmt.Errorf("no IPv6 default route outside the tunnel")
}
