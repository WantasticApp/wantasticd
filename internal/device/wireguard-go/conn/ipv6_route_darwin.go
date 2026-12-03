//go:build darwin

package conn

import (
	"context"
	"net"
	"net/netip"
	"os/exec"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/net/ipv6"
	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

// inProcessRoutes makes PreferredIPv6Interface read the routing table from
// a routing socket instead of running netstat: inside the macOS app
// extension no subprocess may run. The device turns it on in embedded mode.
var inProcessRoutes atomic.Bool

// SetInProcessRoutes switches PreferredIPv6Interface to the routing socket.
func SetInProcessRoutes(on bool) { inProcessRoutes.Store(on) }

// PreferredIPv6Interface returns the physical interface carrying macOS's
// first IPv6 default route. A dual-homed Mac can have global IPv6 addresses
// on both Ethernet and Wi-Fi while only one interface reaches remote peers.
func PreferredIPv6Interface() string {
	if inProcessRoutes.Load() {
		return preferredIPv6InterfaceFromRIB(usableRouteInterface)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/usr/sbin/netstat", "-rn", "-f", "inet6").Output()
	if err != nil {
		return ""
	}
	return parsePreferredIPv6Interface(string(out), usableRouteInterface)
}

func usableRouteInterface(name string) bool {
	iface, err := net.InterfaceByName(name)
	return err == nil && iface.Flags&net.FlagUp != 0 && iface.Flags&net.FlagLoopback == 0
}

// preferredIPv6InterfaceFromRIB is parsePreferredIPv6Interface on the IPv6
// routing table read in-process, in the order netstat prints it (netstat
// reads the same sysctl).
func preferredIPv6InterfaceFromRIB(usable func(string) bool) string {
	rib, err := route.FetchRIB(unix.AF_INET6, route.RIBTypeRoute, 0)
	if err != nil {
		return ""
	}
	msgs, err := route.ParseRIB(route.RIBTypeRoute, rib)
	if err != nil {
		return ""
	}
	return preferredIPv6InterfaceFromMessages(msgs, func(index int) string {
		iface, err := net.InterfaceByIndex(index)
		if err != nil {
			return ""
		}
		return iface.Name
	}, usable)
}

func preferredIPv6InterfaceFromMessages(msgs []route.Message, nameOf func(int) string, usable func(string) bool) string {
	for _, m := range msgs {
		rm, ok := m.(*route.RouteMessage)
		if !ok || rm.Flags&unix.RTF_HOST != 0 || !isIPv6DefaultRoute(rm.Addrs) {
			continue
		}
		name := nameOf(rm.Index)
		if name == "" || strings.HasPrefix(name, "utun") || strings.HasPrefix(name, "ipsec") {
			continue
		}
		if usable(name) {
			return name
		}
	}
	return ""
}

// isIPv6DefaultRoute reports whether a route's addresses are ::/0, which
// netstat prints as "default".
func isIPv6DefaultRoute(addrs []route.Addr) bool {
	if len(addrs) <= unix.RTAX_DST {
		return false
	}
	dst, ok := addrs[unix.RTAX_DST].(*route.Inet6Addr)
	if !ok || dst.IP != [16]byte{} {
		return false
	}
	if len(addrs) <= unix.RTAX_NETMASK || addrs[unix.RTAX_NETMASK] == nil {
		return true
	}
	mask, ok := addrs[unix.RTAX_NETMASK].(*route.Inet6Addr)
	return ok && mask.IP == [16]byte{}
}

func parsePreferredIPv6Interface(table string, usable func(string) bool) string {
	for _, line := range strings.Split(table, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 || fields[0] != "default" {
			continue
		}
		for _, field := range fields[3:] {
			if strings.HasPrefix(field, "utun") || strings.HasPrefix(field, "ipsec") {
				continue
			}
			if usable(field) {
				return field
			}
		}
	}
	return ""
}

func bindPreferredIPv6Interface(udp *net.UDPConn) ipv6Pin {
	name := PreferredIPv6Interface()
	if name == "" {
		return ipv6Pin{}
	}
	iface, err := net.InterfaceByName(name)
	if err != nil {
		return ipv6Pin{}
	}
	raw, err := udp.SyscallConn()
	if err != nil {
		return ipv6Pin{}
	}
	// The IPv6 socket stays bound to its UDP port; this only selects the
	// working interface for outbound packets and inbound replies.
	_ = raw.Control(func(fd uintptr) {
		_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF, iface.Index)
	})
	// IPV6_BOUND_IF selects an egress interface, but macOS may still pick a
	// temporary source address that the remote network cannot return to
	// (docs/p2p-davidmac-2026-11-28.md: only a concrete IPV6_PKTINFO source
	// made the pair work). Select a source that we also announce as a direct
	// P2P candidate. Keep the listener on [::] so it can receive packets for
	// other local addresses.
	pin, _ := repinIPv6Source(ipv6Pin{ifIndex: iface.Index}, nil)
	return pin
}

// ipv6InterfaceAddrs lists the addresses on the interface with this index;
// replaced by tests (this Mac may have no global IPv6).
var ipv6InterfaceAddrs = func(index int) ([]net.IP, error) {
	iface, err := net.InterfaceByIndex(index)
	if err != nil {
		return nil, err
	}
	addrs, err := iface.Addrs()
	if err != nil {
		return nil, err
	}
	ips := make([]net.IP, 0, len(addrs))
	for _, addr := range addrs {
		if ipnet, ok := addr.(*net.IPNet); ok {
			ips = append(ips, ipnet.IP)
		}
	}
	return ips, nil
}

// repinIPv6Source checks the pinned source against the interface it is
// pinned on, and picks another one when it is stale: gone from the
// interface (its lifetime ended, DHCPv6 or SLAAC replaced it, the interface
// bounced), or, when announced (this device's IPv6 P2P candidates) holds
// any, no longer one of them. Peers punch towards the announced addresses,
// and a stateful firewall in front of a peer drops replies from another
// source. A still-valid source is kept: switching it would move every
// direct path's 5-tuple for nothing. The new source is the first announced
// address on the interface, else its first public address; none leaves the
// choice to the kernel (no IPV6_PKTINFO). It reports whether the pin
// changed. A socket that was never pinned to an interface (no IPv6 default
// route at open) is left alone: a move reopens it.
func repinIPv6Source(pin ipv6Pin, announced []netip.Addr) (ipv6Pin, bool) {
	if pin.ifIndex == 0 {
		return pin, false
	}
	ips, err := ipv6InterfaceAddrs(pin.ifIndex)
	if err != nil {
		ips = nil // the interface is gone: unpin
	}
	var public []net.IP
	for _, ip := range ips {
		if isPublicIPv6Source(ip) {
			public = append(public, ip)
		}
	}
	isAnnounced := func(ip net.IP) bool {
		a, ok := netip.AddrFromSlice(ip)
		if !ok {
			return false
		}
		return slices.Contains(announced, a.Unmap())
	}
	anyAnnounced := false
	for _, ip := range public {
		if isAnnounced(ip) {
			anyAnnounced = true
			break
		}
	}
	if pin.src != nil {
		for _, ip := range public {
			if ip.Equal(pin.src) && (!anyAnnounced || isAnnounced(ip)) {
				return pin, false
			}
		}
	}
	var src net.IP
	for _, ip := range public {
		if !anyAnnounced || isAnnounced(ip) {
			src = ip
			break
		}
	}
	if src == nil && pin.src == nil && pin.control == nil {
		return pin, false
	}
	next := ipv6Pin{ifIndex: pin.ifIndex}
	if src != nil {
		next.src = append(net.IP(nil), src.To16()...)
		next.control = (&ipv6.ControlMessage{Src: next.src, IfIndex: pin.ifIndex}).Marshal()
	}
	return next, true
}

func isPublicIPv6Source(ip net.IP) bool {
	ip16 := ip.To16()
	return ip.To4() == nil && ip16 != nil && ip16[0]&0xe0 == 0x20 // 2000::/3
}
