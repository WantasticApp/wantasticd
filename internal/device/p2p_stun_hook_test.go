package device

import (
	"net"
	"net/netip"
	"testing"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
)

// The P2P client's STUN matcher sees UDP datagrams before WireGuard: what it
// consumes reaches WireGuard as an empty slot, everything else unchanged.
func TestFallbackBindHandsSTUNToP2PHook(t *testing.T) {
	b := newFallbackBind(conn.NewStdNetBind())
	fns, port, err := b.Open(0)
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	b.SetP2PSTUNHandler(func(p []byte, _ conn.Endpoint) bool { return len(p) > 0 && p[0] == 0x01 && p[1] == 0x01 })

	sender, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()
	to := netip.AddrPortFrom(netip.MustParseAddr("127.0.0.1"), port)
	stun := append([]byte{0x01, 0x01, 0, 12, 0x21, 0x12, 0xa4, 0x42}, make([]byte, 24)...)
	wg := wgPacket(4, 64)
	got := map[string]int{}
	deadline := time.Now().Add(2 * time.Second)
	for _, p := range [][]byte{stun, wg} {
		if _, err := sender.WriteToUDPAddrPort(p, to); err != nil {
			t.Fatal(err)
		}
	}
	// A receive function fills up to BatchSize datagrams and needs that many
	// buffers, as WireGuard passes it: on Linux the bind reads a batch into
	// its own tail slots and copies into the caller's, so a short slice drops
	// datagrams (wireguard-go's StdNetBind contract).
	bufs := make([][]byte, b.BatchSize())
	for i := range bufs {
		bufs[i] = make([]byte, 2048)
	}
	sizes := make([]int, len(bufs))
	eps := make([]conn.Endpoint, len(bufs))
	// A receive blocks until a datagram arrives; closing the bind ends a
	// lost-datagram wait as a failure instead of hanging the test binary.
	watchdog := time.AfterFunc(5*time.Second, func() { b.Close() })
	defer watchdog.Stop()
	for got["wg"]+got["consumed"] < 2 && time.Now().Before(deadline) {
		n, err := fns[0](bufs, sizes, eps)
		if err != nil {
			t.Fatalf("receive (got %v): %v", got, err)
		}
		for i := 0; i < n; i++ {
			switch {
			case sizes[i] == 0:
				got["consumed"]++
			case wgMessageType(bufs[i][:sizes[i]]) == 4:
				got["wg"]++
			default:
				t.Fatalf("unexpected datagram %x", bufs[i][:sizes[i]])
			}
		}
	}
	if got["consumed"] != 1 || got["wg"] != 1 {
		t.Fatalf("consumed %d STUN, passed %d WireGuard; want 1 and 1", got["consumed"], got["wg"])
	}
	if b.UsingTCPFallback() {
		t.Fatal("a fresh bind reports the TCP fallback")
	}
	b.SetP2PSTUNHandler(nil)
}
