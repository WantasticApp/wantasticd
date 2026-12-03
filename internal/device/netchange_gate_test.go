package device

import (
	"testing"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/device/wireguard-go/conn"
	wg "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
	"wantastic-agent/internal/platform/sockprotect"
)

// network.changed reopens the sockets (and restarts the port mapper) only
// for a real move: path updates whose candidates are on the same networks
// cost one Register. A new Android network handle is always a move, the
// addresses alike or not: the sockets are bound to the old one.
func TestNetworkChangedRebindsOnlyOnAMove(t *testing.T) {
	bind := newFallbackBind(conn.NewStdNetBind())
	wd := wg.NewDevice(tuntest.NewChannelTUN().TUN(), bind, wg.NewLogger(wg.LogLevelSilent, ""))
	defer wd.Close()
	if err := wd.Up(); err != nil {
		t.Fatal(err)
	}
	wd.StartP2P()
	d := &Device{config: &config.Config{DisablePortMapping: true}, bind: bind, running: true}
	d.wg.Store(wd)
	d.boundNetwork.Store(sockprotect.Network())
	rebinds := func() uint64 {
		d.mu.RLock()
		defer d.mu.RUnlock()
		return d.portMapGen
	}

	for range 3 {
		if err := d.NetworkChanged(); err != nil {
			t.Fatal(err)
		}
	}
	if n := rebinds(); n != 0 {
		t.Fatalf("%d rebinds for path updates that moved nothing", n)
	}

	old := sockprotect.Network()
	defer sockprotect.SetNetwork(old)
	sockprotect.SetNetwork(old + 7)
	if err := d.NetworkChanged(); err != nil {
		t.Fatal(err)
	}
	if n := rebinds(); n != 1 {
		t.Fatalf("%d rebinds for a new network handle, want 1", n)
	}
	if err := d.NetworkChanged(); err != nil {
		t.Fatal(err)
	}
	if n := rebinds(); n != 1 {
		t.Fatalf("the same handle again rebound: %d", n)
	}
	if wd.ListenPort() == 0 {
		t.Fatal("no socket after the rebind")
	}
}
