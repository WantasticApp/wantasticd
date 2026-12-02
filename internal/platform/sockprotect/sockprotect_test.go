package sockprotect

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"slices"
	"sync"
	"syscall"
	"testing"
	"time"
)

// recorder is a hook that records the fds it is handed.
type recorder struct {
	mu   sync.Mutex
	fds  []int
	fail bool
}

func (r *recorder) hook(fd int) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.fds = append(r.fds, fd)
	if r.fail {
		return errors.New("refused")
	}
	return nil
}

func (r *recorder) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.fds)
}

func install(t *testing.T) *recorder {
	t.Helper()
	r := &recorder{}
	SetHook(r.hook)
	t.Cleanup(func() { SetHook(nil) })
	return r
}

func TestNoHookPassesThrough(t *testing.T) {
	SetHook(nil)
	if Enabled() {
		t.Fatal("enabled without a hook")
	}
	if err := Protect(42); err != nil {
		t.Fatal(err)
	}
	c, err := ListenConfig().ListenPacket(context.Background(), "udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
}

func TestControlAndDialers(t *testing.T) {
	r := install(t)
	if !Enabled() {
		t.Fatal("not enabled with a hook")
	}

	pc, err := ListenConfig().ListenPacket(context.Background(), "udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Close()
	if r.count() != 1 {
		t.Fatalf("listen: %d fds protected", r.count())
	}

	// The dialer's own Control still runs, after the protection.
	var order []string
	d := Dialer(&net.Dialer{Timeout: time.Second, Control: func(_, _ string, _ syscall.RawConn) error {
		order = append(order, "own")
		return nil
	}})
	if d.Timeout != time.Second {
		t.Fatal("Dialer lost the dialer's settings")
	}
	c, err := d.Dial("udp4", pc.LocalAddr().String())
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	if r.count() != 2 || !slices.Equal(order, []string{"own"}) {
		t.Fatalf("dial: %d fds protected, controls %v", r.count(), order)
	}

	// ControlContext is chained the same way.
	ran := false
	d = Dialer(&net.Dialer{ControlContext: func(context.Context, string, string, syscall.RawConn) error {
		ran = true
		return nil
	}})
	if c, err = d.Dial("udp4", pc.LocalAddr().String()); err != nil {
		t.Fatal(err)
	}
	c.Close()
	if r.count() != 3 || !ran {
		t.Fatalf("dial with ControlContext: %d fds, own control ran %t", r.count(), ran)
	}

	// A refusal fails the socket.
	r.mu.Lock()
	r.fail = true
	r.mu.Unlock()
	if _, err := Dialer(nil).Dial("udp4", pc.LocalAddr().String()); err == nil {
		t.Fatal("a refused socket was dialed")
	}
	if err := Protect(7); err == nil {
		t.Fatal("Protect did not report the refusal")
	}
}

// TestProtectConn checks ProtectConn on a socket opened without a Control
// (as golang.org/x/net/icmp does): it reaches the hook with that socket's
// fd, refuses what has no fd, and passes through without a hook.
func TestProtectConn(t *testing.T) {
	pc, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Close()
	if err := ProtectConn(struct{}{}); err != nil {
		t.Fatalf("without a hook: %v", err)
	}
	r := install(t)
	if err := ProtectConn(pc); err != nil || r.count() != 1 {
		t.Fatalf("ProtectConn: %v, %d fds protected", err, r.count())
	}
	if err := ProtectConn(struct{}{}); err == nil {
		t.Fatal("a value with no socket was protected")
	}
}

func TestTransportAndDefaults(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) }))
	defer srv.Close()
	r := install(t)

	get := func(c *http.Client) {
		t.Helper()
		resp, err := c.Get(srv.URL)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
	}
	get(&http.Client{Transport: Transport()})
	if r.count() != 1 {
		t.Fatalf("Transport: %d fds protected", r.count())
	}
	// Installing a hook routed the default transport through it: a client
	// with no Transport of its own is covered too.
	http.DefaultTransport.(*http.Transport).CloseIdleConnections()
	get(&http.Client{})
	if r.count() != 2 {
		t.Fatalf("default transport: %d fds protected", r.count())
	}
}

// TestResolverUsesNetworkServers checks that Resolver asks the servers of
// SetDNSServers, over protected sockets.
func TestResolverUsesNetworkServers(t *testing.T) {
	server, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	asked := make(chan struct{}, 8)
	go func() {
		buf := make([]byte, 512)
		for {
			if _, _, err := server.ReadFrom(buf); err != nil {
				return
			}
			asked <- struct{}{}
		}
	}()
	r := install(t)
	if err := SetDNSServers([]string{server.LocalAddr().String(), "not an address"}); err == nil {
		t.Fatal("a bad server was accepted silently")
	}
	t.Cleanup(func() { SetDNSServers(nil) })
	if got := DNSServers(); len(got) != 1 || got[0].String() != server.LocalAddr().String() {
		t.Fatalf("servers = %v", got)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	_, _ = Resolver().LookupHost(ctx, "hub.example.test")
	select {
	case <-asked:
	case <-time.After(2 * time.Second):
		t.Fatal("the network's DNS server was not asked")
	}
	if r.count() == 0 {
		t.Fatal("the DNS socket was not protected")
	}
}

func TestSetDNSServersAndNetwork(t *testing.T) {
	t.Cleanup(func() { SetDNSServers(nil); SetNetwork(0) })
	if err := SetDNSServers([]string{"192.0.2.53", "[2001:db8::53]:5353", "::ffff:198.51.100.1"}); err != nil {
		t.Fatal(err)
	}
	want := []netip.AddrPort{
		netip.MustParseAddrPort("192.0.2.53:53"),
		netip.MustParseAddrPort("[2001:db8::53]:5353"),
		netip.MustParseAddrPort("198.51.100.1:53"),
	}
	if got := DNSServers(); !slices.Equal(got, want) {
		t.Fatalf("servers = %v", got)
	}
	if err := SetDNSServers(nil); err != nil || DNSServers() != nil {
		t.Fatalf("clear: %v %v", err, DNSServers())
	}
	SetNetwork(4294967307)
	if Network() != 4294967307 {
		t.Fatal("network handle lost")
	}
}

// TestResolverFallsBackWithoutServers checks that with no servers from the
// host (none yet, an empty list or only bad entries) the core's names go to
// the public fallback resolvers, never to the Go resolver's 127.0.0.1 and
// ::1 default (Android has no resolv.conf), and to the host's servers again
// once it sends some.
func TestResolverFallsBackWithoutServers(t *testing.T) {
	t.Cleanup(func() { SetDNSServers(nil) })
	asked := func() map[netip.AddrPort]bool {
		seen := map[netip.AddrPort]bool{}
		for range 2 * len(fallbackDNS) {
			seen[nextDNSServer()] = true
		}
		return seen
	}
	for _, servers := range [][]string{nil, {}, {"not an address"}} {
		_ = SetDNSServers(servers)
		seen := asked()
		if len(seen) != len(fallbackDNS) {
			t.Fatalf("servers %q: asked %v", servers, seen)
		}
		for _, s := range fallbackDNS {
			if !seen[s] || s.Addr().IsLoopback() {
				t.Fatalf("servers %q: asked %v", servers, seen)
			}
		}
	}
	if err := SetDNSServers([]string{"192.0.2.53"}); err != nil {
		t.Fatal(err)
	}
	if seen := asked(); len(seen) != 1 || !seen[netip.MustParseAddrPort("192.0.2.53:53")] {
		t.Fatalf("with a network server: asked %v", seen)
	}
}
