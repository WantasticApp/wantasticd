//go:build darwin

package portmap

import (
	"net/netip"
	"testing"

	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

func defaultRoute(index int, flags int, gw [4]byte) *route.RouteMessage {
	addrs := make([]route.Addr, unix.RTAX_NETMASK+1)
	addrs[unix.RTAX_DST] = &route.Inet4Addr{}
	addrs[unix.RTAX_GATEWAY] = &route.Inet4Addr{IP: gw}
	addrs[unix.RTAX_NETMASK] = &route.Inet4Addr{}
	return &route.RouteMessage{Index: index, Flags: flags, Addrs: addrs}
}

func TestGatewayFromMessages(t *testing.T) {
	names := map[int]string{1: "en0", 2: "en7", 9: "utun4"}
	nameOf := func(i int) string { return names[i] }
	up := unix.RTF_UP | unix.RTF_GATEWAY

	lan := &route.RouteMessage{Index: 1, Flags: unix.RTF_UP, Addrs: []route.Addr{
		&route.Inet4Addr{IP: [4]byte{192, 168, 1, 0}}, &route.LinkAddr{Index: 1}, &route.Inet4Addr{IP: [4]byte{255, 255, 255, 0}},
	}}
	msgs := []route.Message{
		lan,
		defaultRoute(9, up, [4]byte{10, 6, 0, 1}),                    // a tunnel's default
		defaultRoute(2, up|unix.RTF_IFSCOPE, [4]byte{10, 0, 0, 1}),   // scoped, another uplink
		defaultRoute(1, up, [4]byte{192, 168, 1, 1}),                 // the primary
		defaultRoute(1, unix.RTF_GATEWAY, [4]byte{192, 168, 1, 254}), // down
	}
	got, err := gatewayFromMessages(msgs, nameOf)
	if err != nil || got != netip.MustParseAddr("192.168.1.1") {
		t.Fatalf("gateway %v, %v; want the unscoped physical default 192.168.1.1", got, err)
	}

	// Only scoped defaults (the primary is the tunnel): the first physical one.
	got, err = gatewayFromMessages([]route.Message{msgs[1], msgs[2]}, nameOf)
	if err != nil || got != netip.MustParseAddr("10.0.0.1") {
		t.Fatalf("gateway %v, %v; want the scoped 10.0.0.1", got, err)
	}

	if _, err := gatewayFromMessages([]route.Message{lan, msgs[1]}, nameOf); err == nil {
		t.Fatal("found a gateway with only a tunnel default")
	}
}

// The live routing table: NAT-PMP on macOS needs a gateway. A host without
// an IPv4 default route (an offline CI runner) only logs.
func TestDefaultGatewayReadsTheRoutingTable(t *testing.T) {
	gw, err := defaultGateway()
	if err != nil {
		t.Logf("no IPv4 default gateway here: %v", err)
		return
	}
	if !gw.Is4() || gw.IsUnspecified() {
		t.Fatalf("gateway %v", gw)
	}
	t.Logf("default gateway %v", gw)
}
