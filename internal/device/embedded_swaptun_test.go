//go:build darwin

package device

import (
	"errors"
	"net/netip"
	"os"
	"slices"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/device/wireguard-go/tun"
	"wantastic-agent/internal/exitnode"
)

// fakeTUN is a socketpair standing in for a host TUN: the core side opens
// like a real one (a plain utun-framed fd), the host side is the test's.
func fakeTUN(t *testing.T) (dev tun.Device, host int) {
	t.Helper()
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { unix.Close(fds[0]); unix.Close(fds[1]) })
	dev, _, err = openEmbeddedTUN(fds[0], 1380)
	if err != nil {
		t.Fatal(err)
	}
	return dev, fds[1]
}

var testPacket = []byte{0x45, 0, 0, 20, 0, 0, 0, 0, 64, 17, 0, 0, 10, 99, 0, 1, 10, 99, 0, 2}

func readOne(t *testing.T, st *swapTUN) <-chan []byte {
	got := make(chan []byte, 1)
	go func() {
		bufs := [][]byte{make([]byte, 1500)}
		sizes := []int{0}
		n, err := st.Read(bufs, sizes, 4)
		if err != nil || n != 1 {
			got <- nil
			return
		}
		got <- bufs[0][4 : 4+sizes[0]]
	}()
	return got
}

func hostSend(t *testing.T, host int) {
	t.Helper()
	if _, err := unix.Write(host, append([]byte{0, 0, 0, unix.AF_INET}, testPacket...)); err != nil {
		t.Fatal(err)
	}
}

func hostRecv(t *testing.T, host int) []byte {
	t.Helper()
	_ = unix.SetsockoptTimeval(host, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &unix.Timeval{Sec: 2})
	buf := make([]byte, 1500)
	n, err := unix.Read(host, buf)
	if err != nil || n < 4 {
		t.Fatalf("host read: %d, %v", n, err)
	}
	return buf[4:n]
}

func waitPacket(t *testing.T, got <-chan []byte, what string) {
	t.Helper()
	select {
	case p := <-got:
		if !slices.Equal(p, testPacket) {
			t.Fatalf("%s: read %x", what, p)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("%s: no packet", what)
	}
}

// TestSwapTUN checks the swappable TUN: before the first fd writes are
// dropped and counted and a read waits; a swap under a blocked read moves
// the read to the new fd and closes the old device; writes follow the
// current fd; Events carries one EventUp; Close ends everything once.
func TestSwapTUN(t *testing.T) {
	closed := 0
	st := newSwapTUN(1380, func() { closed++ })
	if ev := <-st.Events(); ev != tun.EventUp {
		t.Fatalf("first event %v", ev)
	}
	if mtu, _ := st.MTU(); mtu != 1380 || st.BatchSize() != 1 {
		t.Fatalf("mtu %d, batch %d", mtu, st.BatchSize())
	}

	// Pending: writes are dropped, a read waits for the first fd.
	pkt := append(make([]byte, 4), testPacket...)
	if n, err := st.Write([][]byte{pkt, pkt}, 4); n != 2 || err != nil || st.Dropped() != 2 {
		t.Fatalf("pending write = %d, %v, dropped %d", n, err, st.Dropped())
	}
	got := readOne(t, st)

	a, hostA := fakeTUN(t)
	if err := st.Swap(a); err != nil {
		t.Fatal(err)
	}
	hostSend(t, hostA)
	waitPacket(t, got, "first fd")
	if n, err := st.Write([][]byte{append(make([]byte, 4), testPacket...)}, 4); n != 1 || err != nil {
		t.Fatalf("write = %d, %v", n, err)
	}
	if p := hostRecv(t, hostA); !slices.Equal(p, testPacket) {
		t.Fatalf("host A read %x", p)
	}

	// Swap under a blocked read.
	got = readOne(t, st)
	time.Sleep(50 * time.Millisecond)
	b, hostB := fakeTUN(t)
	if err := st.Swap(b); err != nil {
		t.Fatal(err)
	}
	if _, err := a.Read([][]byte{make([]byte, 64)}, []int{0}, 4); !errors.Is(err, os.ErrClosed) {
		t.Fatalf("the old device is still open (%v)", err)
	}
	hostSend(t, hostB)
	waitPacket(t, got, "after the swap")
	if _, err := st.Write([][]byte{append(make([]byte, 4), testPacket...)}, 4); err != nil {
		t.Fatal(err)
	}
	if p := hostRecv(t, hostB); !slices.Equal(p, testPacket) {
		t.Fatalf("host B read %x", p)
	}
	if st.Dropped() != 2 {
		t.Fatalf("dropped %d after the swap", st.Dropped())
	}

	// Close ends a blocked read, closes the current device and the events,
	// and runs onClose once.
	got = readOne(t, st)
	time.Sleep(50 * time.Millisecond)
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	st.Close()
	select {
	case p := <-got:
		if p != nil {
			t.Fatal("a read after Close returned a packet")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Close did not end the blocked read")
	}
	if _, ok := <-st.Events(); ok {
		t.Fatal("events still open after Close")
	}
	if closed != 1 {
		t.Fatalf("onClose ran %d times", closed)
	}
	c, _ := fakeTUN(t)
	if err := st.Swap(c); !errors.Is(err, os.ErrClosed) {
		t.Fatalf("swap after Close = %v", err)
	}
	if _, err := st.Write([][]byte{pkt}, 4); !errors.Is(err, os.ErrClosed) {
		t.Fatalf("write after Close = %v", err)
	}
}

// TestEmbeddedPendingTUN checks EnableEmbedded with fd -1 and
// SetEmbeddedTUN's fd ownership: fds handed over are the core's (the
// previous one closed at each swap, the last at DisableEmbedded); a fixed
// start refuses a swap; a bad fd is refused.
func TestEmbeddedPendingTUN(t *testing.T) {
	if EnableEmbedded(-2, nil) == nil {
		t.Fatal("fd -2 accepted")
	}
	if SetEmbeddedTUN(3) == nil {
		t.Fatal("SetEmbeddedTUN outside embedded mode succeeded")
	}
	if err := EnableEmbedded(-1, nil); err != nil {
		t.Fatal(err)
	}
	h := embedded.Load()
	if !h.swap || h.tunFD != -1 {
		t.Fatalf("pending host: swap %t, fd %d", h.swap, h.tunFD)
	}
	if SetEmbeddedTUN(-1) == nil {
		t.Fatal("fd -1 accepted by SetEmbeddedTUN")
	}
	pair := func() int {
		fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { unix.Close(fds[1]) })
		return fds[0]
	}
	isOpen := func(fd int) bool {
		_, err := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0)
		return err == nil
	}
	a, b := pair(), pair()
	if err := SetEmbeddedTUN(a); err != nil {
		t.Fatal(err)
	}
	if err := SetEmbeddedTUN(b); err != nil {
		t.Fatal(err)
	}
	if isOpen(a) || !isOpen(b) {
		t.Fatalf("after a swap: a open %t, b open %t", isOpen(a), isOpen(b))
	}
	DisableEmbedded()
	if isOpen(b) {
		t.Fatal("DisableEmbedded left the core's fd open")
	}

	fixed := pair()
	t.Cleanup(func() { unix.Close(fixed) })
	if err := EnableEmbedded(fixed, nil); err != nil {
		t.Fatal(err)
	}
	c := pair()
	t.Cleanup(func() { unix.Close(c) })
	if SetEmbeddedTUN(c) == nil {
		t.Fatal("a fixed start took a new fd")
	}
	DisableEmbedded()
	if !isOpen(fixed) || !isOpen(c) {
		t.Fatal("the host's fds were closed")
	}

	// A SetEmbeddedTUN that loaded the host just before a stop (wt_set_tun
	// racing wt_stop) must fail and leave its fd with the caller, not take
	// it after DisableEmbedded closed the core's fds.
	if err := EnableEmbedded(-1, nil); err != nil {
		t.Fatal(err)
	}
	stale := embedded.Load()
	DisableEmbedded()
	late := pair()
	t.Cleanup(func() { unix.Close(late) })
	if stale.setTUN(late) == nil {
		t.Fatal("a stopped core took a tun fd")
	}
	if !isOpen(late) || stale.tunFD != -1 || stale.ownFD {
		t.Fatalf("after a late set: fd open %t, host fd %d, owned %t", isOpen(late), stale.tunFD, stale.ownFD)
	}
}

// TestEmbeddedRouteSinkMatchesRecorder checks that the exit engine's route
// intents (exitnode.RouteSink) give the same network settings as the route
// commands the recorder reads, with an exit node on and after it is off.
func TestEmbeddedRouteSinkMatchesRecorder(t *testing.T) {
	routes := exitnode.PlanClientRoutes(exitnode.ClientPlan{
		Bypass:    []netip.Addr{netip.MustParseAddr("198.51.100.4")},
		BlockIPv6: true,
	})
	run := func(viaSink bool) (on, off NetworkSettings) {
		t.Helper()
		if err := EnableEmbedded(99, nil); err != nil {
			t.Fatal(err)
		}
		defer DisableEmbedded()
		d := &Device{config: &config.Config{
			Server:    config.Server{Endpoint: "203.0.113.7"},
			Interface: config.Interface{Addresses: []netip.Prefix{netip.MustParsePrefix("10.6.85.98/32")}, MTU: 1420},
		}}
		if err := addRouteOS("tun0", "10.6.85.96/27"); err != nil {
			t.Fatal(err)
		}
		host := d.exitHost()
		if host.Routes == nil {
			t.Fatal("the embedded exit host has no route sink")
		}
		if !viaSink {
			host.Routes = nil // the route commands, as before the sink
		}
		gw, err := exitnode.DefaultGateway(host, "tun0")
		if err != nil {
			t.Fatal(err)
		}
		for _, r := range routes {
			if err := host.InstallRoute(r, "tun0", gw); err != nil {
				t.Fatal(err)
			}
		}
		on = d.NetworkSettings()
		for i := len(routes) - 1; i >= 0; i-- {
			if err := host.RemoveRoute(routes[i], "tun0", gw); err != nil {
				t.Fatal(err)
			}
		}
		return on, d.NetworkSettings()
	}
	sinkOn, sinkOff := run(true)
	cmdOn, cmdOff := run(false)
	if !sinkOn.DefaultRoute || !slices.Equal(sinkOn.IncludedRoutes, cmdOn.IncludedRoutes) ||
		!slices.Equal(sinkOn.ExcludedRoutes, cmdOn.ExcludedRoutes) || sinkOn.DefaultRoute != cmdOn.DefaultRoute {
		t.Fatalf("exit on: sink %+v, commands %+v", sinkOn, cmdOn)
	}
	if sinkOff.DefaultRoute || !slices.Equal(sinkOff.IncludedRoutes, cmdOff.IncludedRoutes) ||
		!slices.Equal(sinkOff.ExcludedRoutes, cmdOff.ExcludedRoutes) {
		t.Fatalf("exit off: sink %+v, commands %+v", sinkOff, cmdOff)
	}
	if !slices.Equal(sinkOn.ExcludedRoutes, []string{"198.51.100.4/32", "203.0.113.7/32"}) ||
		!slices.Equal(sinkOn.IncludedRoutes, []string{"10.6.85.96/27", "::/1", "8000::/1"}) {
		t.Fatalf("settings with the exit on = %+v", sinkOn)
	}
}
