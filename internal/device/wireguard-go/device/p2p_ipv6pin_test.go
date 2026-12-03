package device

import (
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"

	"wantastic-agent/internal/device/wireguard-go/conn"
)

// refreshBind records the IPv6 re-pin requests the device forwards to it.
type refreshBind struct {
	conn.Bind
	mu    sync.Mutex
	calls [][]netip.Addr
}

func (b *refreshBind) RefreshIPv6Source(announced []netip.Addr) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.calls = append(b.calls, append([]netip.Addr(nil), announced...))
	return false
}

type wrapBind struct{ conn.Bind }

func (w wrapBind) Unwrap() conn.Bind { return w.Bind }

// Every Register hands the bind the IPv6 addresses it announces, through a
// wrapping bind (the hub's TCP fallback), so the macOS socket's pinned
// source follows an address rotation that reopens nothing.
func TestRegisterRefreshesIPv6SourceWithAnnounced(t *testing.T) {
	client := newPhase1Client(t)
	bind := &refreshBind{}
	client.device.net.bind = wrapBind{bind}
	v4 := net.UDPAddr{IP: net.IPv4(192, 168, 1, 20).To4(), Port: 51820}
	v6 := net.UDPAddr{IP: net.ParseIP("2001:db8:1:2:bbbb::2"), Port: 51820}
	client.localCandidates = func(int) []net.UDPAddr { return []net.UDPAddr{v4, v6} }
	client.register()
	bind.mu.Lock()
	calls := bind.calls
	bind.mu.Unlock()
	if len(calls) != 1 || len(calls[0]) != 1 || calls[0][0] != netip.MustParseAddr("2001:db8:1:2:bbbb::2") {
		t.Fatalf("re-pin requests %v, want one with the announced IPv6 address", calls)
	}
	if client.device.RefreshIPv6Source(nil) {
		t.Fatal("a bind that changed nothing reported a change")
	}
	client.device.net.bind = nil
	if client.device.RefreshIPv6Source(nil) {
		t.Fatal("no bind reported a change")
	}
}

// A punch asked for right after the candidates were enumerated in another
// order, or with a new temporary IPv6 address in the same /64, is the same
// network: the request goes out at once instead of waiting for a Register's
// RegisterAck. A new /64 still waits.
func TestPunchDoesNotWaitForReorderedCandidates(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	v4 := net.UDPAddr{IP: net.IPv4(192, 168, 1, 20).To4(), Port: 51820}
	v6 := net.UDPAddr{IP: net.ParseIP("2001:db8:1:2:aaaa::1"), Port: 51820}
	client.localCandidates = func(int) []net.UDPAddr { return []net.UDPAddr{v4, v6} }
	client.register()
	client.handleRegisterAck(registerAck(7, testUDP("203.0.113.5:40000")))
	key := testPublicKey(0x38)
	addPeer := func(id uint32) {
		client.mu.Lock()
		client.peers[id] = &DiscoveredPeer{ID: id, PublicKey: key, P2PCapable: true, State: P2PStateDiscovered,
			AssignedIP: net.IPv4(10, 255, 0, byte(id)).To4()}
		client.attemptGates[id] = new(atomic.Int64)
		client.mu.Unlock()
	}

	rotated := net.UDPAddr{IP: net.ParseIP("2001:db8:1:2:bbbb::2"), Port: 51820}
	client.localCandidates = func(int) []net.UDPAddr { return []net.UDPAddr{rotated, v4} }
	registered := client.lastRegister.Load()
	addPeer(70)
	if !client.tryP2PByID(70) {
		t.Fatal("attempt refused")
	}
	if _, waiting := client.pendingPunch[70]; waiting || client.lastRegister.Load() != registered {
		t.Fatal("reordered candidates in the same networks waited for a Register")
	}

	moved := net.UDPAddr{IP: net.ParseIP("2001:db8:9:9::2"), Port: 51820}
	client.localCandidates = func(int) []net.UDPAddr { return []net.UDPAddr{v4, moved} }
	addPeer(71)
	client.tryP2PByID(71)
	if _, waiting := client.pendingPunch[71]; !waiting || client.lastRegister.Load() == registered {
		t.Fatal("a new /64 did not register before the punch")
	}
}

// StartEpochSince starts an epoch only when none started since the reading,
// so a wake whose network check already started one does not start two.
func TestStartEpochSince(t *testing.T) {
	client := newPhase1Client(t)
	epoch := client.Epoch()
	if !client.StartEpochSince(epoch, "woke from doze") || client.Epoch() != epoch+1 {
		t.Fatalf("epoch %d, want %d", client.Epoch(), epoch+1)
	}
	if client.StartEpochSince(epoch, "woke from doze") || client.Epoch() != epoch+1 {
		t.Fatal("a second epoch for the same wake")
	}
	var nilClient *P2PClient
	if nilClient.StartEpochSince(0, "x") || nilClient.Epoch() != 0 {
		t.Fatal("nil client")
	}
}
