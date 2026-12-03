//go:build darwin

package platforms

import (
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

// macSlowRefresh bounds how often port names, the computer name and the
// network-time setting (systemsetup is slow) are re-read.
const macSlowRefresh = 5 * time.Minute

type macProbe struct {
	run CommandRunner
	// inProcess reads only what needs no subprocess (inside the app
	// extension): sysctl, interface ioctls and the interface MIB. The
	// hardware overview, serial number, computer name, network-time
	// setting and Wi-Fi details have no such source and are left out.
	inProcess bool

	mu       sync.Mutex
	hw       macHardwareOverview
	hwDone   bool
	slowAt   time.Time
	ports    map[string]string
	computer string
	ntp      timeState
	servers  []string
}

func newDesktopProbe(run CommandRunner) desktopProbe { return &macProbe{run: run} }

func newEmbeddedDesktopProbe() desktopProbe { return &macProbe{run: refuseCommand, inProcess: true} }

func (p *macProbe) output(ctx context.Context, timeout time.Duration, name string, args ...string) string {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	out, err := p.run(ctx, name, args...)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func (p *macProbe) collect(ctx context.Context) *desktopSnapshot {
	p.mu.Lock()
	defer p.mu.Unlock()

	slow := time.Since(p.slowAt) > macSlowRefresh
	// Read once; a Mac (or VM) that reports no model retries only with the
	// slow refresh, not on every collect.
	if !p.inProcess && (!p.hwDone || slow && p.hw.MachineModel == "") {
		p.hw = parseSPHardware([]byte(p.output(ctx, 10*time.Second, "system_profiler", "SPHardwareDataType", "-json")))
		p.hwDone = true
	}
	if slow && p.inProcess {
		p.ports = macWiFiPorts()
		p.servers = parseNTPConfServers(readTextFile("/etc/ntp.conf"))
		p.slowAt = time.Now()
	} else if slow {
		p.ports = parseHardwarePorts(p.output(ctx, 5*time.Second, "networksetup", "-listallhardwareports"))
		p.computer = p.output(ctx, 3*time.Second, "scutil", "--get", "ComputerName")
		switch out := strings.ToLower(p.output(ctx, 10*time.Second, "systemsetup", "-getusingnetworktime")); {
		case strings.HasSuffix(out, ": on"):
			p.ntp = timeState{Enabled: true, Known: true}
		case strings.HasSuffix(out, ": off"):
			p.ntp = timeState{Enabled: false, Known: true}
		}
		p.servers = parseNTPConfServers(readTextFile("/etc/ntp.conf"))
		p.slowAt = time.Now()
	}

	model, _ := unix.Sysctl("hw.model")
	osVersion, _ := unix.Sysctl("kern.osproductversion")
	osBuild, _ := unix.Sysctl("kern.osversion")
	arch, _ := unix.Sysctl("hw.machine")
	cpu, _ := unix.Sysctl("machdep.cpu.brand_string")
	memBytes, _ := unix.SysctlUint64("hw.memsize")

	snap := &desktopSnapshot{
		Manufacturer:    "Apple",
		ModelName:       firstNonEmpty(p.hw.MachineName, appleModelName(arch)),
		ModelNumber:     firstNonEmpty(p.hw.ModelNumber, p.hw.MachineModel, model),
		HardwareVersion: firstNonEmpty(p.hw.MachineModel, model),
		SoftwareVersion: osVersion,
		SerialNumber:    p.hw.Serial,
		ComputerName:    p.computer,
		ProcessorModel:  firstNonEmpty(p.hw.Chip, cpu, p.hw.CPU),
		Architecture:    arch,
		MemTotalKiB:     memBytes / 1024,
		Time:            p.ntp,
		NTPServers:      p.servers,
		Interfaces:      make(map[string]desktopInterface),
	}
	if osVersion != "" {
		snap.Description = appleOSLabel + " " + osVersion
		if osBuild != "" {
			snap.Description += " (" + osBuild + ")"
		}
	}
	if host, err := os.Hostname(); err == nil {
		snap.Hostname = strings.TrimSuffix(host, ".local")
	}
	if tv, err := unix.SysctlTimeval("kern.boottime"); err == nil && tv.Sec > 0 {
		snap.UptimeSeconds = int64(time.Since(time.Unix(tv.Sec, int64(tv.Usec)*1000)).Seconds())
	}
	if p.inProcess {
		snap.MemFreeKiB = macFreeMemoryKiB()
	} else if pageSize, freePages := parseVMStat(p.output(ctx, 3*time.Second, "vm_stat")); pageSize > 0 {
		snap.MemFreeKiB = pageSize * freePages / 1024
	}
	if target, err := os.Readlink("/etc/localtime"); err == nil {
		snap.TimeZone = zoneFromLocaltime(target)
	}

	ifaces, _ := net.Interfaces()
	var counters map[string]desktopCounters
	if p.inProcess {
		counters = macInterfaceCounters(ifaces)
	} else {
		counters = parseNetstatIBN(p.output(ctx, 5*time.Second, "netstat", "-ibn"))
	}
	for _, iface := range ifaces {
		info := desktopInterface{
			Wireless: p.ports[iface.Name] == "Wi-Fi",
			Tunnel:   strings.HasPrefix(iface.Name, "utun") || strings.HasPrefix(iface.Name, "ipsec") || strings.HasPrefix(iface.Name, "gif") || strings.HasPrefix(iface.Name, "stf"),
		}
		if c, ok := counters[iface.Name]; ok {
			info.Stats, info.StatsKnown = c, true
		}
		snap.Interfaces[iface.Name] = info
	}
	if !p.inProcess {
		snap.WiFi = p.wifi(ctx, ifaces)
	}
	return snap
}

// macWiFiPorts is parseHardwarePorts without networksetup: the en*
// interfaces whose functional type (SIOCGIFFUNCTIONALTYPE, what ifconfig -v
// reports as "type: Wi-Fi") is infrastructure Wi-Fi. awdl, llw, ap and
// tunnels riding on Wi-Fi report Wi-Fi types too but are no Wi-Fi port.
func macWiFiPorts() map[string]string {
	ports := map[string]string{}
	ifaces, err := net.Interfaces()
	if err != nil {
		return ports
	}
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM, 0)
	if err != nil {
		return ports
	}
	defer unix.Close(fd)
	for _, iface := range ifaces {
		if strings.HasPrefix(iface.Name, "en") && macFunctionalType(fd, iface.Name) == ifrTypeFunctionalWiFiInfra {
			ports[iface.Name] = "Wi-Fi"
		}
	}
	return ports
}

const (
	// siocGIFFunctionalType is SIOCGIFFUNCTIONALTYPE, _IOWR('i', 173,
	// struct ifreq), from <sys/sockio.h>.
	siocGIFFunctionalType      = 0xc02069ad
	ifrTypeFunctionalWiFiInfra = 3 // IFRTYPE_FUNCTIONAL_WIFI_INFRA
)

func macFunctionalType(fd int, name string) uint32 {
	var req [32]byte // struct ifreq: the name, then a 16-byte union
	if len(name) >= unix.IFNAMSIZ {
		return 0
	}
	copy(req[:unix.IFNAMSIZ], name)
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), siocGIFFunctionalType, uintptr(unsafe.Pointer(&req[0]))); errno != 0 {
		return 0
	}
	return *(*uint32)(unsafe.Pointer(&req[unix.IFNAMSIZ]))
}

// macFreeMemoryKiB is vm_stat's "Pages free" in KiB, from sysctl.
func macFreeMemoryKiB() uint64 {
	free, err := unix.SysctlUint32("vm.page_free_count")
	if err != nil {
		return 0
	}
	pageSize, err := unix.SysctlUint32("vm.pagesize")
	if err != nil || pageSize == 0 {
		return 0
	}
	return uint64(free) * uint64(pageSize) / 1024
}

// macInterfaceCounters is parseNetstatIBN without netstat: the same if_data64
// counters netstat -ibn prints, read per interface from the interface MIB
// (net.link.generic.system.ifdata.<index>.general). The routing socket's
// interface list carries them too, but there the byte counts are rounded
// and cut to 32 bits for unprivileged readers.
func macInterfaceCounters(ifaces []net.Interface) map[string]desktopCounters {
	counters := make(map[string]desktopCounters, len(ifaces))
	for _, iface := range ifaces {
		if c, ok := macIfData(iface.Index); ok {
			counters[iface.Name] = c
		}
	}
	return counters
}

// ifmibDataOffset is where if_data64 starts in struct ifmibdata
// (<net/if_mib.h>): the name, then nine u_int.
const ifmibDataOffset = unix.IFNAMSIZ + 9*4

func macIfData(index int) (desktopCounters, bool) {
	// net.link.generic (CTL_NET, PF_LINK, NETLINK_GENERIC), then
	// IFMIB_IFDATA, the interface index and IFDATA_GENERAL.
	b, err := unix.SysctlRaw("net.link.generic", 2, index, 1)
	if err != nil {
		return desktopCounters{}, false
	}
	return parseIfmibData(b)
}

func parseIfmibData(b []byte) (desktopCounters, bool) {
	if len(b) < ifmibDataOffset+int(unsafe.Sizeof(unix.IfData64{})) {
		return desktopCounters{}, false
	}
	var d unix.IfData64
	copy(unsafe.Slice((*byte)(unsafe.Pointer(&d)), unsafe.Sizeof(d)), b[ifmibDataOffset:])
	return desktopCounters{
		PacketsReceived: d.Ipackets, ErrorsReceived: d.Ierrors, BytesReceived: d.Ibytes,
		PacketsSent: d.Opackets, ErrorsSent: d.Oerrors, BytesSent: d.Obytes,
	}, true
}

// wifi reads the Wi-Fi adapters. wdutil describes the primary one; any other
// (a USB adapter) gets its power state only.
func (p *macProbe) wifi(ctx context.Context, ifaces []net.Interface) []desktopWiFi {
	var devices []string
	for dev, port := range p.ports {
		if port == "Wi-Fi" {
			devices = append(devices, dev)
		}
	}
	if len(devices) == 0 {
		return nil
	}
	sort.Strings(devices)
	primary := parseWdutilWiFi(p.output(ctx, 10*time.Second, "wdutil", "info"))
	byName := make(map[string]net.Interface, len(ifaces))
	for _, iface := range ifaces {
		byName[iface.Name] = iface
	}
	out := make([]desktopWiFi, 0, len(devices))
	for _, dev := range devices {
		w := desktopWiFi{Interface: dev}
		if primary.Interface == dev {
			w = primary
		} else {
			w.PowerOn = strings.HasSuffix(p.output(ctx, 3*time.Second, "networksetup", "-getairportpower", dev), ": On")
		}
		if iface, ok := byName[dev]; ok && len(iface.HardwareAddr) == 6 {
			w.MAC = iface.HardwareAddr
		}
		out = append(out, w)
	}
	return out
}

func (p *macProbe) invalidate() {
	p.mu.Lock()
	p.slowAt = time.Time{}
	p.mu.Unlock()
}

// setHostname sets the three macOS names: ComputerName keeps what the user
// typed, LocalHostName (Bonjour) and HostName take its hostname form.
func (p *macProbe) setHostname(ctx context.Context, name string) error {
	name = strings.TrimSpace(name)
	label := desktopHostnameLabel(name)
	if err := validDesktopHostname(label); err != nil {
		return err
	}
	defer p.invalidate()
	for _, args := range [][]string{
		{"--set", "ComputerName", name},
		{"--set", "LocalHostName", label},
		{"--set", "HostName", label},
	} {
		if _, err := p.run(ctx, "scutil", args...); err != nil {
			return err
		}
	}
	return nil
}

func (p *macProbe) setTimeZone(ctx context.Context, zone string) error {
	zone = strings.TrimSpace(zone)
	if zone == "" || strings.Contains(zone, "..") || strings.HasPrefix(zone, "/") || !fileExists(filepath.Join("/usr/share/zoneinfo", zone)) {
		return errors.New("unknown time zone " + strconv.Quote(zone) + "; use an IANA name such as Europe/Paris")
	}
	_, err := p.run(ctx, "systemsetup", "-settimezone", zone)
	return err
}

func (p *macProbe) setTimeEnabled(ctx context.Context, on bool) error {
	defer p.invalidate()
	value := "off"
	if on {
		value = "on"
	}
	_, err := p.run(ctx, "systemsetup", "-setusingnetworktime", value)
	return err
}

// setNTPServers points timed at servers. systemsetup takes one server and
// rewrites /etc/ntp.conf, so the full list is written after it.
func (p *macProbe) setNTPServers(ctx context.Context, servers []string) error {
	servers, err := normalizeNTPServers(servers)
	if err != nil {
		return err
	}
	if len(servers) == 0 {
		servers = []string{"time.apple.com"}
	}
	defer p.invalidate()
	if _, err := p.run(ctx, "systemsetup", "-setnetworktimeserver", servers[0]); err != nil {
		return err
	}
	if len(servers) > 1 {
		var body strings.Builder
		for _, server := range servers {
			body.WriteString("server " + server + "\n")
		}
		if _, err := writeFileIfChanged("/etc/ntp.conf", body.String()); err != nil {
			return err
		}
	}
	return nil
}

func (p *macProbe) setWiFiRadio(ctx context.Context, ifname string, on bool) error {
	value := "on"
	if !on {
		if err := ensureNotLastUplink(ifname); err != nil {
			return err
		}
		value = "off"
	}
	_, err := p.run(ctx, "networksetup", "-setairportpower", ifname, value)
	return err
}
