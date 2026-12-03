//go:build darwin

package device

import (
	"context"
	"encoding/binary"
	"net/netip"
	"slices"
	"testing"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
	"golang.org/x/sys/unix"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/exitnode"
)

// TestEmbeddedRecordsRoutes checks that in embedded mode route changes,
// including the exit-node engine's route commands, land in the network
// settings instead of being run.
func TestEmbeddedRecordsRoutes(t *testing.T) {
	changes := 0
	if err := EnableEmbedded(99, func() { changes++ }); err != nil {
		t.Fatal(err)
	}
	defer DisableEmbedded()
	if EnableEmbedded(99, nil) == nil {
		t.Fatal("embedded mode enabled twice")
	}
	d := &Device{config: &config.Config{
		Server:    config.Server{Endpoint: "203.0.113.7", AllowedIPs: []string{"10.6.85.96/27"}},
		Interface: config.Interface{Addresses: []netip.Prefix{netip.MustParsePrefix("10.6.85.98/32")}, MTU: 1420, DNS: []string{"10.6.85.97"}},
	}}

	// Tenant routes go through addRouteOS.
	if err := addRouteOS("utun9", "10.6.85.96/27"); err != nil {
		t.Fatal(err)
	}
	if err := addRouteOS("utun9", "192.168.50.0/24"); err != nil {
		t.Fatal(err)
	}
	if err := removeRouteOS("utun9", "192.168.50.0/24"); err != nil {
		t.Fatal(err)
	}

	// A P2P peer inside the tenant prefix changes nothing the host applies;
	// one outside it is a route of its own.
	if err := addRouteOS("utun9", "10.6.85.100/32"); err != nil {
		t.Fatal(err)
	}
	if got := d.NetworkSettings().IncludedRoutes; !slices.Equal(got, []string{"10.6.85.96/27"}) {
		t.Fatalf("routes with a covered peer = %v", got)
	}
	if err := addRouteOS("utun9", "10.7.0.5/32"); err != nil {
		t.Fatal(err)
	}
	if got := d.NetworkSettings().IncludedRoutes; !slices.Equal(got, []string{"10.6.85.96/27", "10.7.0.5/32"}) {
		t.Fatalf("routes with an outside peer = %v", got)
	}
	for _, r := range []string{"10.6.85.100/32", "10.7.0.5/32"} {
		if err := removeRouteOS("utun9", r); err != nil {
			t.Fatal(err)
		}
	}

	// Exit-node client routes go through the engine's host.
	host := d.exitHost()
	gw, err := exitnode.DefaultGateway(host, "utun9")
	if err != nil {
		t.Fatalf("default gateway: %v", err)
	}
	routes := exitnode.PlanClientRoutes(exitnode.ClientPlan{
		Bypass:    []netip.Addr{netip.MustParseAddr("198.51.100.4")},
		BlockIPv6: true,
	})
	for _, r := range routes {
		c, err := exitnode.RouteAddCmd(host.OS, r, "utun9", gw)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := host.Run(c); err != nil {
			t.Fatalf("%s: %v", c, err)
		}
	}
	s := d.NetworkSettings()
	if !s.DefaultRoute ||
		!slices.Equal(s.IncludedRoutes, []string{"10.6.85.96/27", "::/1", "8000::/1"}) ||
		!slices.Equal(s.ExcludedRoutes, []string{"198.51.100.4/32", "203.0.113.7/32"}) ||
		!slices.Equal(s.Addresses, []string{"10.6.85.98/32"}) ||
		!slices.Equal(s.DNSServers, []string{"10.6.85.97"}) ||
		!slices.Equal(s.DNSMatchDomains, []string{"wantastic.internal", "85.6.10.in-addr.arpa"}) ||
		s.TunnelRemoteAddress != "203.0.113.7" || s.MTU != 1420 {
		t.Fatalf("settings with an exit node = %+v", s)
	}

	// Deleting as deactivateLocked does (split default first) restores
	// normal routing.
	for i := len(routes) - 1; i >= 0; i-- {
		c, _ := exitnode.RouteDelCmd(host.OS, routes[i], "utun9", gw)
		if _, err := host.Run(exitnode.Cmd{Name: c.Name, Args: stripInterface(c.Args)}); err != nil {
			t.Fatal(err)
		}
	}
	s = d.NetworkSettings()
	if s.DefaultRoute || !slices.Equal(s.IncludedRoutes, []string{"10.6.85.96/27"}) ||
		!slices.Equal(s.ExcludedRoutes, []string{"203.0.113.7/32"}) {
		t.Fatalf("settings after the exit node = %+v", s)
	}
	if changes == 0 {
		t.Fatal("no change was signalled")
	}

	// Nothing else runs.
	if _, err := host.Run(exitnode.Cmd{Name: "/sbin/pfctl", Args: []string{"-E"}}); err == nil {
		t.Fatal("pfctl ran in embedded mode")
	}
	if _, err := host.Run(exitnode.PFFlushCmd()); err == nil {
		t.Fatal("pfctl ran in embedded mode")
	}
}

func TestNetworkSettingsOutsideEmbedded(t *testing.T) {
	var d *Device
	s := d.NetworkSettings()
	if s.Addresses == nil || s.IncludedRoutes == nil || s.ExcludedRoutes == nil || s.DNSServers == nil || s.DNSMatchDomains == nil {
		t.Fatalf("nil lists would encode as null: %+v", s)
	}
	if Embedded() {
		t.Fatal("embedded mode is on by default")
	}
}

// TestEmbeddedTUNTakesPingReplies checks that echo replies to a
// DialTunnelPing connection are taken off the TUN write path (and reach the
// connection with the caller's identifier), while other packets, including
// replies to the host's own pings, are written to the fd.
func TestEmbeddedTUNTakesPingReplies(t *testing.T) {
	if err := EnableEmbedded(99, nil); err != nil {
		t.Fatal(err)
	}
	defer DisableEmbedded()
	var sent [][]byte
	d := &Device{config: &config.Config{Interface: config.Interface{
		Addresses: []netip.Prefix{netip.MustParsePrefix("10.6.85.98/32")},
	}}}
	conn, err := d.DialTunnelPing(context.Background(), "ping4", "10.6.85.97")
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.(*tunnelPingConn).send = func(p []byte) bool { sent = append(sent, p); return true }
	req, _ := (&icmp.Message{Type: ipv4.ICMPTypeEcho, Body: &icmp.Echo{ID: 4321, Seq: 3, Data: []byte("x")}}).Marshal(nil)
	if _, err := conn.Write(req); err != nil {
		t.Fatal(err)
	}
	if len(sent) != 1 {
		t.Fatalf("sent %d packets", len(sent))
	}
	out := sent[0]
	if out[0] != 0x45 || netip.AddrFrom4([4]byte(out[12:16])).String() != "10.6.85.98" ||
		netip.AddrFrom4([4]byte(out[16:20])).String() != "10.6.85.97" {
		t.Fatalf("echo request header % x", out[:20])
	}
	wireID := binary.BigEndian.Uint16(out[24:26])

	reply := func(id uint16, from string) []byte {
		b, _ := (&icmp.Message{Type: ipv4.ICMPTypeEchoReply, Body: &icmp.Echo{ID: int(id), Seq: 3, Data: []byte("x")}}).Marshal(nil)
		pkt := make([]byte, 20+len(b))
		pkt[0], pkt[8], pkt[9] = 0x45, 64, 1
		binary.BigEndian.PutUint16(pkt[2:], uint16(len(pkt)))
		a := netip.MustParseAddr(from).As4()
		copy(pkt[12:16], a[:])
		copy(pkt[16:20], out[12:16])
		copy(pkt[20:], b)
		return append(make([]byte, 16), pkt...) // offset 16, as WireGuard writes
	}
	rec := &recordingTUN{}
	tun := &embeddedTUN{exitGuardTUN: exitGuardTUN{Device: rec, guard: newExitGuard()}, pings: &embedded.Load().pings}
	bufs := [][]byte{reply(wireID, "10.6.85.97"), reply(4321, "10.6.85.97"), reply(wireID, "10.6.85.99")}
	if n, err := tun.Write(bufs, 16); err != nil || n != 3 {
		t.Fatalf("write = %d, %v", n, err)
	}
	if len(rec.written) != 2 {
		t.Fatalf("%d packets reached the fd, want the 2 that are not ours", len(rec.written))
	}
	buf := make([]byte, 1500)
	_ = conn.SetReadDeadline(time.Now().Add(time.Second))
	n, err := conn.Read(buf)
	if err != nil {
		t.Fatal(err)
	}
	m, err := icmp.ParseMessage(1, buf[:n])
	if err != nil || m.Type != ipv4.ICMPTypeEchoReply || m.Body.(*icmp.Echo).ID != 4321 || m.Body.(*icmp.Echo).Seq != 3 {
		t.Fatalf("reply = %+v, %v", m, err)
	}
	conn.Close()
	if n, _ := tun.Write([][]byte{reply(wireID, "10.6.85.97")}, 16); n != 1 || len(rec.written) != 3 {
		t.Fatal("a reply for a closed connection was taken")
	}
}

// TestEmbeddedFailedStartReleasesTUN checks that a start failing after the
// TUN was opened closes it: a WireGuard reader left on the duplicate of the
// host's fd would take packets meant for the next start.
func TestEmbeddedFailedStartReleasesTUN(t *testing.T) {
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fds[0])
	defer unix.Close(fds[1])
	if err := EnableEmbedded(fds[0], nil); err != nil {
		t.Fatal(err)
	}
	defer DisableEmbedded()
	d, _ := New(&config.Config{
		PrivateKey: "not a key",
		Server:     config.Server{Endpoint: "127.0.0.1", Port: 9},
		Interface:  config.Interface{Addresses: []netip.Prefix{netip.MustParsePrefix("10.6.85.98/32")}, MTU: 1380, TUNMode: true},
	})
	if err := d.Start(); err == nil {
		t.Fatal("start with a bad private key succeeded")
	}
	if d.IsRunning() || d.nativeTun != nil || d.device != nil || d.wg.Load() != nil {
		t.Fatal("the failed start left its tunnel device behind")
	}
	// Nothing reads the host's fd any more: a packet sent to it stays there.
	pkt := []byte{0, 0, 0, unix.AF_INET, 0x45}
	if _, err := unix.Write(fds[1], pkt); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond)
	_ = unix.SetsockoptTimeval(fds[0], unix.SOL_SOCKET, unix.SO_RCVTIMEO, &unix.Timeval{Sec: 1})
	buf := make([]byte, 64)
	if n, err := unix.Read(fds[0], buf); err != nil || n != len(pkt) {
		t.Fatalf("the packet was taken by a leftover reader (read %d, %v)", n, err)
	}
}
