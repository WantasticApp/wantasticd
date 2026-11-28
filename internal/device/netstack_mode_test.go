package device

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/device/wireguard-go/tun"
)

func netstackTestConfig(t *testing.T, tunMode bool) *config.Config {
	t.Helper()
	key := func() string {
		var b [32]byte
		if _, err := rand.Read(b[:]); err != nil {
			t.Fatal(err)
		}
		b[0] &= 248
		b[31] = (b[31] & 127) | 64
		return base64.StdEncoding.EncodeToString(b[:])
	}
	return &config.Config{
		DeviceID:   "netstack-test",
		PrivateKey: key(),
		Server: config.Server{
			Endpoint:   "127.0.0.1",
			Port:       9, // discard: the handshake never completes, which is fine here
			PublicKey:  key(),
			AllowedIPs: []string{"10.255.255.32/27"},
		},
		Interface: config.Interface{
			Addresses: []netip.Prefix{netip.MustParsePrefix("10.255.255.40/27")},
			MTU:       1420,
			DNS:       []string{"10.255.255.33"},
			TUNMode:   tunMode,
			TUNName:   "wantastic-test0",
		},
		DisablePortMapping: true,
	}
}

func stubNativeTUN(t *testing.T, fn func(string, int) (tun.Device, error)) {
	t.Helper()
	orig := createNativeTUN
	createNativeTUN = fn
	t.Cleanup(func() { createNativeTUN = orig })
}

// TUNMode=false must run on the userspace netstack without ever touching a
// system TUN, and every host-routing feature must degrade without failing.
func TestStartNetstackModeWhenTUNModeOff(t *testing.T) {
	stubNativeTUN(t, func(string, int) (tun.Device, error) {
		t.Fatal("system TUN must not be created when tun_mode is off")
		return nil, nil
	})
	d, err := New(netstackTestConfig(t, false))
	if err != nil {
		t.Fatal(err)
	}
	if err := d.Start(); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer d.Stop()

	if !d.UsesNetstack() || d.tunnelNetstack() == nil {
		t.Fatal("netstack is not active")
	}
	if d.nativeTun != nil || d.GetTUNName() != "" {
		t.Fatalf("native TUN state set: tun=%v name=%q", d.nativeTun, d.GetTUNName())
	}
	if d.exitEngine() != nil {
		t.Fatal("exit engine must not run on the netstack")
	}

	st := d.ExitStatus()
	if st.Supported || st.ClientSupported || st.UnsupportedReason == "" || st.ClientUnsupportedReason == "" {
		t.Fatalf("exit status should report unsupported with a reason: %+v", st)
	}
	if err := d.SetExitOffer(true); !errors.Is(err, errNetstackUnsupported) {
		t.Fatalf("SetExitOffer(true) = %v", err)
	}
	if err := d.SetExitOffer(false); err != nil {
		t.Fatalf("SetExitOffer(false) = %v", err)
	}
	if _, err := d.UseExitNode("10.255.255.41", 0); !errors.Is(err, errNetstackUnsupported) {
		t.Fatalf("UseExitNode = %v", err)
	}
	if err := d.ClearExitNode(); err != nil {
		t.Fatalf("ClearExitNode = %v", err)
	}
	if _, err := d.EnableLocalAccess(); !errors.Is(err, errNetstackUnsupported) {
		t.Fatalf("EnableLocalAccess = %v", err)
	}
	if _, _, err := d.GetTransferStats(); err != nil {
		t.Fatalf("GetTransferStats: %v", err)
	}
	d.addPeerRoute(net.ParseIP("10.255.255.41")) // must be a no-op
	if len(d.systemRoutes) != 0 {
		t.Fatalf("host routes added on the netstack: %v", d.systemRoutes)
	}

	// A tunnel address is dialed through the netstack: listen on the
	// overlay IP inside the stack and reach it via DialContext.
	ln, err := d.tunnelNetstack().ListenTCPAddrPort(netip.MustParseAddrPort("10.255.255.40:7000"))
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		c, err := ln.Accept()
		if err == nil {
			_, _ = c.Write([]byte("ok"))
			c.Close()
		}
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, err := d.DialContext(ctx, "tcp", "10.255.255.40:7000")
	if err != nil {
		t.Fatalf("dial tunnel address: %v", err)
	}
	b, _ := io.ReadAll(c)
	c.Close()
	if string(b) != "ok" {
		t.Fatalf("tunnel dial read %q", b)
	}

	// Anything outside the tunnel still uses the host network.
	host, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer host.Close()
	go func() {
		if c, err := host.Accept(); err == nil {
			c.Close()
		}
	}()
	hc, err := d.DialContext(ctx, "tcp", host.Addr().String())
	if err != nil {
		t.Fatalf("dial host address: %v", err)
	}
	hc.Close()

	if err := d.Stop(); err != nil {
		t.Fatalf("Stop: %v", err)
	}
	if d.tunnelNetstack() != nil {
		t.Fatal("netstack still active after Stop")
	}
	if _, err := d.DialTunnel(ctx, "tcp", "10.255.255.40:7000"); err == nil {
		t.Fatal("DialTunnel after Stop should fail")
	}
}

// TUNMode=true is an explicit request for a system TUN: a creation failure
// is returned (no silent netstack fallback on desktops).
func TestStartTUNModeCreateErrorIsReturned(t *testing.T) {
	stubNativeTUN(t, func(string, int) (tun.Device, error) {
		return nil, errors.New("no /dev/net/tun")
	})
	d, err := New(netstackTestConfig(t, true))
	if err != nil {
		t.Fatal(err)
	}
	err = d.Start()
	if err == nil {
		d.Stop()
		t.Fatal("Start succeeded without a TUN")
	}
	if d.IsRunning() || d.UsesNetstack() || d.tunnelNetstack() != nil {
		t.Fatalf("unexpected state after failed start: running=%v netstack=%v", d.IsRunning(), d.UsesNetstack())
	}
	if st := d.ExitStatus(); st.UnsupportedReason == netstackUnsupportedReason {
		t.Fatalf("TUN-mode device reported netstack limits: %+v", st)
	}
}

func TestParseDNSAddrs(t *testing.T) {
	got := parseDNSAddrs([]string{"10.255.255.33", " 1.1.1.1:53 ", "bogus", "::ffff:8.8.8.8"})
	want := []string{"10.255.255.33", "1.1.1.1", "8.8.8.8"}
	if len(got) != len(want) {
		t.Fatalf("got %v", got)
	}
	for i := range want {
		if got[i].String() != want[i] {
			t.Fatalf("got %v want %v", got, want)
		}
	}
}
