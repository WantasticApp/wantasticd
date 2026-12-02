//go:build darwin

package conn

import (
	"testing"

	"golang.org/x/net/route"
	"golang.org/x/sys/unix"
)

func TestPreferredIPv6RouteSkipsTunnel(t *testing.T) {
	table := `Routing tables
Internet6:
Destination  Gateway       Flags  Netif  Expire
default      fe80::%utun8  UGcIg  utun8
default      fe80::1%en1   UGcIg  en1
default      fe80::1%en0   UGcIg  en0
`
	got := parsePreferredIPv6Interface(table, func(name string) bool { return name == "en0" || name == "en1" })
	if got != "en1" {
		t.Fatalf("preferred interface = %q, want en1", got)
	}
}

// TestPreferredIPv6RouteFromMessages is the same table as routing socket
// messages, as the app extension reads it: tunnels and host routes are
// skipped, the first usable ::/0 wins.
func TestPreferredIPv6RouteFromMessages(t *testing.T) {
	def := func(index int, mask route.Addr) route.Message {
		addrs := make([]route.Addr, unix.RTAX_NETMASK+1)
		addrs[unix.RTAX_DST] = &route.Inet6Addr{}
		addrs[unix.RTAX_NETMASK] = mask
		return &route.RouteMessage{Index: index, Flags: unix.RTF_UP | unix.RTF_GATEWAY, Addrs: addrs}
	}
	host := def(4, nil).(*route.RouteMessage)
	host.Flags |= unix.RTF_HOST
	other := def(5, nil).(*route.RouteMessage)
	other.Addrs[unix.RTAX_DST] = &route.Inet6Addr{IP: [16]byte{0x20, 0x01}}
	names := map[int]string{1: "utun8", 2: "en1", 3: "en0", 4: "en2", 5: "en3"}
	usable := func(name string) bool { return name != "en1" }
	msgs := []route.Message{host, other, def(1, nil), def(2, &route.Inet6Addr{}), def(3, &route.Inet6Addr{})}
	if got := preferredIPv6InterfaceFromMessages(msgs, func(i int) string { return names[i] }, usable); got != "en0" {
		t.Fatalf("preferred interface = %q, want en0", got)
	}
}

// TestPreferredIPv6InterfaceInProcessMatchesNetstat compares the routing
// socket read with netstat's answer on this machine.
func TestPreferredIPv6InterfaceInProcessMatchesNetstat(t *testing.T) {
	want := PreferredIPv6Interface()
	SetInProcessRoutes(true)
	defer SetInProcessRoutes(false)
	if got := PreferredIPv6Interface(); got != want {
		t.Fatalf("in-process preferred IPv6 interface = %q, netstat = %q", got, want)
	}
}
