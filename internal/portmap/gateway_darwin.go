//go:build darwin

package portmap

import (
	"errors"
	"net"
	"net/netip"
	"strings"

	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

// defaultGateway returns the IPv4 default gateway from the routing table,
// read in-process through a sysctl (as conn/ipv6_route_darwin.go reads the
// IPv6 one): no /proc on macOS, and no subprocess may run inside the app
// extension. Used by the daemon and the embedded core alike.
func defaultGateway() (netip.Addr, error) {
	rib, err := route.FetchRIB(unix.AF_INET, route.RIBTypeRoute, 0)
	if err != nil {
		return netip.Addr{}, err
	}
	msgs, err := route.ParseRIB(route.RIBTypeRoute, rib)
	if err != nil {
		return netip.Addr{}, err
	}
	return gatewayFromMessages(msgs, func(index int) string {
		iface, err := net.InterfaceByIndex(index)
		if err != nil {
			return ""
		}
		return iface.Name
	})
}

// gatewayFromMessages picks the IPv4 default route's gateway: the unscoped
// default first (the system's primary), else the first interface-scoped
// one. Defaults through tunnels are skipped (utun, ipsec, ppp): with an exit
// node or another VPN up, the primary default can be a tunnel, while the
// router to ask for a port mapping is the physical uplink's gateway.
func gatewayFromMessages(msgs []route.Message, nameOf func(int) string) (netip.Addr, error) {
	var scoped netip.Addr
	for _, m := range msgs {
		rm, ok := m.(*route.RouteMessage)
		if !ok || rm.Flags&unix.RTF_UP == 0 || rm.Flags&unix.RTF_GATEWAY == 0 || rm.Flags&unix.RTF_HOST != 0 {
			continue
		}
		gw, ok := ipv4DefaultGateway(rm.Addrs)
		if !ok {
			continue
		}
		name := nameOf(rm.Index)
		if name == "" || isTunnelInterface(name) {
			continue
		}
		if rm.Flags&unix.RTF_IFSCOPE == 0 {
			return gw, nil
		}
		if !scoped.IsValid() {
			scoped = gw
		}
	}
	if scoped.IsValid() {
		return scoped, nil
	}
	return netip.Addr{}, errors.New("no default IPv4 gateway")
}

// ipv4DefaultGateway returns the gateway of a 0.0.0.0/0 route.
func ipv4DefaultGateway(addrs []route.Addr) (netip.Addr, bool) {
	if len(addrs) <= unix.RTAX_GATEWAY {
		return netip.Addr{}, false
	}
	dst, ok := addrs[unix.RTAX_DST].(*route.Inet4Addr)
	if !ok || dst.IP != [4]byte{} {
		return netip.Addr{}, false
	}
	if len(addrs) > unix.RTAX_NETMASK && addrs[unix.RTAX_NETMASK] != nil {
		if mask, ok := addrs[unix.RTAX_NETMASK].(*route.Inet4Addr); !ok || mask.IP != [4]byte{} {
			return netip.Addr{}, false
		}
	}
	gw, ok := addrs[unix.RTAX_GATEWAY].(*route.Inet4Addr)
	if !ok {
		return netip.Addr{}, false
	}
	addr := netip.AddrFrom4(gw.IP)
	if addr.IsUnspecified() {
		return netip.Addr{}, false
	}
	return addr, true
}

func isTunnelInterface(name string) bool {
	for _, prefix := range []string{"utun", "ipsec", "ppp", "tun", "wg"} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}
