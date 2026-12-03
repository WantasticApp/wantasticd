//go:build darwin

package conn

import (
	"errors"
	"net"
	"net/netip"
	"testing"
	"time"

	"golang.org/x/net/ipv6"
)

// fakeIPv6Addrs replaces the interface address read for one test.
func fakeIPv6Addrs(t *testing.T, addrs *[]net.IP) {
	t.Helper()
	old := ipv6InterfaceAddrs
	ipv6InterfaceAddrs = func(int) ([]net.IP, error) { return *addrs, nil }
	t.Cleanup(func() { ipv6InterfaceAddrs = old })
}

func pinnedSource(t *testing.T, pin ipv6Pin) net.IP {
	t.Helper()
	if pin.control == nil {
		return nil
	}
	var cm ipv6.ControlMessage
	if err := cm.Parse(pin.control); err != nil {
		t.Fatal(err)
	}
	// Parse reads IPV6_PKTINFO as a received packet's, into Dst.
	if !cm.Dst.Equal(pin.src) || cm.IfIndex != pin.ifIndex {
		t.Fatalf("control message src=%v if=%d, pin src=%v if=%d", cm.Dst, cm.IfIndex, pin.src, pin.ifIndex)
	}
	return cm.Dst
}

// The pinned source is set when the socket opens. A new address in the
// same /64 reopens nothing, so the pin must follow on its own: when the
// pinned address leaves the interface, and when it is no longer announced.
func TestRepinIPv6SourceFollowsTheInterface(t *testing.T) {
	a := net.ParseIP("2001:db8:1:2::a")
	b := net.ParseIP("2001:db8:1:2::b")
	linkLocal := net.ParseIP("fe80::1")
	addrs := []net.IP{linkLocal, a, b}
	fakeIPv6Addrs(t, &addrs)

	pin, changed := repinIPv6Source(ipv6Pin{ifIndex: 4}, nil)
	if !changed || !pinnedSource(t, pin).Equal(a) {
		t.Fatalf("first pin %v (changed %v), want %v", pin.src, changed, a)
	}
	if next, changed := repinIPv6Source(pin, nil); changed || !next.src.Equal(a) {
		t.Fatal("a source still on the interface was re-pinned")
	}
	// Announced holds the pinned one among others: keep it.
	if _, changed := repinIPv6Source(pin, []netip.Addr{netip.MustParseAddr("2001:db8:1:2::a"), netip.MustParseAddr("2001:db8:1:2::b")}); changed {
		t.Fatal("an announced source was re-pinned")
	}
	// No longer announced (peers punch towards b): move to b.
	next, changed := repinIPv6Source(pin, []netip.Addr{netip.MustParseAddr("2001:db8:1:2::b")})
	if !changed || !pinnedSource(t, next).Equal(b) {
		t.Fatalf("unannounced source: pin %v (changed %v), want %v", next.src, changed, b)
	}
	// Announced addresses not on this interface say nothing about it.
	if _, changed := repinIPv6Source(pin, []netip.Addr{netip.MustParseAddr("2001:db8:7::1")}); changed {
		t.Fatal("announced addresses on another interface re-pinned the source")
	}

	// The pinned address expires inside the same /64.
	c := net.ParseIP("2001:db8:1:2::c")
	addrs = []net.IP{linkLocal, c}
	next, changed = repinIPv6Source(pin, nil)
	if !changed || !pinnedSource(t, next).Equal(c) || next.ifIndex != 4 {
		t.Fatalf("vanished source: pin %v (changed %v), want %v", next.src, changed, c)
	}

	// No public address left: unpinned, the kernel chooses; then stable.
	addrs = []net.IP{linkLocal}
	next, changed = repinIPv6Source(next, nil)
	if !changed || next.control != nil || next.src != nil || next.ifIndex != 4 {
		t.Fatalf("no public address: %+v (changed %v), want unpinned", next, changed)
	}
	if _, changed := repinIPv6Source(next, nil); changed {
		t.Fatal("an unpinned socket without public addresses changed")
	}
	// One appears again: pinned.
	addrs = []net.IP{b}
	if next, changed = repinIPv6Source(next, nil); !changed || !pinnedSource(t, next).Equal(b) {
		t.Fatalf("address back: pin %v (changed %v)", next.src, changed)
	}

	// A socket never bound to an interface is left alone.
	if _, changed := repinIPv6Source(ipv6Pin{}, nil); changed {
		t.Fatal("an unbound socket was pinned")
	}
}

// A send from a pinned source the host no longer has fails (EADDRNOTAVAIL);
// the bind re-pins and sends again, so the packet is not lost and later
// sends work. A refresh through RefreshIPv6Source does the same without a
// failed send.
func TestSendRepinsWhenThePinnedSourceVanished(t *testing.T) {
	recv, err := net.ListenUDP("udp6", &net.UDPAddr{IP: net.IPv6loopback})
	if err != nil {
		t.Skipf("no IPv6 loopback: %v", err)
	}
	defer recv.Close()
	lo, err := net.InterfaceByName("lo0")
	if err != nil {
		t.Skip("no lo0")
	}
	var addrs []net.IP // lo0 has no public address: re-pinning unpins
	fakeIPv6Addrs(t, &addrs)

	bind := NewStdNetBind().(*StdNetBind)
	if _, _, err := bind.Open(0); err != nil {
		t.Fatal(err)
	}
	defer bind.Close()
	if bind.ipv6 == nil {
		t.Skip("no IPv6 socket")
	}
	gone := net.ParseIP("2001:db8:dead::1")
	stale := ipv6Pin{ifIndex: lo.Index, src: gone,
		control: (&ipv6.ControlMessage{Src: gone, IfIndex: lo.Index}).Marshal()}
	bind.mu.Lock()
	bind.ipv6Pin = stale
	bind.mu.Unlock()

	// What the kernel says for that source, without the bind's retry.
	_, _, rawErr := bind.ipv6.WriteMsgUDP([]byte("x"), stale.control, recv.LocalAddr().(*net.UDPAddr))
	if !errPinnedSourceGone(rawErr) {
		t.Skipf("the kernel accepted or refused the stale source differently: %v", rawErr)
	}

	ep, err := bind.ParseEndpoint(recv.LocalAddr().String())
	if err != nil {
		t.Fatal(err)
	}
	if err := bind.Send([][]byte{[]byte("hello")}, ep); err != nil {
		t.Fatalf("send after the source vanished: %v", err)
	}
	_ = recv.SetReadDeadline(time.Now().Add(2 * time.Second))
	buf := make([]byte, 16)
	n, _, err := recv.ReadFromUDP(buf)
	if err != nil || string(buf[:n]) != "hello" {
		t.Fatalf("received %q, %v", buf[:n], err)
	}
	bind.mu.Lock()
	pin := bind.ipv6Pin
	bind.mu.Unlock()
	if pin.control != nil {
		t.Fatalf("still pinned to %v", pin.src)
	}

	// RefreshIPv6Source does it before any send fails.
	bind.mu.Lock()
	bind.ipv6Pin = stale
	bind.mu.Unlock()
	if !bind.RefreshIPv6Source(nil) {
		t.Fatal("refresh kept a source the interface does not have")
	}
	if bind.RefreshIPv6Source(nil) {
		t.Fatal("a second refresh changed it again")
	}
	if err := bind.Send([][]byte{[]byte("again")}, ep); err != nil {
		t.Fatal(err)
	}
}

// Send errors the pin does not explain are returned, not retried forever.
func TestErrPinnedSourceGone(t *testing.T) {
	if errPinnedSourceGone(errors.New("x")) || errPinnedSourceGone(nil) {
		t.Fatal("unrelated error")
	}
}
