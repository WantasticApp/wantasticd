package device

import (
	"net"
	"net/netip"
	"testing"
	"time"
)

// Reviewer reproductions (2026-12-03), now regression tests.

// dropOverlayAddrs used to ask WireGuard's routing table whether an address
// belongs to the coordinator. Local Access (syncLocalAccessRoutes) puts
// other sites' LANs on the hub peer, and a config without AllowedIPs gives
// it 0.0.0.0/0: the device's own physical LAN address then routed to the
// hub and was dropped as a candidate, so same-LAN direct paths were lost.
// Only the tunnel's own addresses are dropped now.
func TestReviewOverlayLookupDropsPhysicalLAN(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	hub := pair[0].dev.allowedips.Lookup(pair[1].ip.AsSlice())
	client.serverPeerKey = hub.handshake.remoteStatic
	// Another site shares 192.168.1.0/24 through Local Access.
	key := hub.handshake.remoteStatic
	if err := pair[0].dev.IpcSet("public_key=" + keyHex(key[:]) + "\nupdate_only=true\nallowed_ip=192.168.1.0/24\n"); err != nil {
		t.Fatal(err)
	}
	ifaces := []p2pLocalInterface{{name: "en0", flags: net.FlagUp, ips: []net.IP{net.IPv4(192, 168, 1, 20).To4()}}}
	dropOverlayAddrs(ifaces, client.overlayAddr)
	if got := filterLocalCandidates(nil, nil, ifaces, "", 51820); len(got) != 1 {
		t.Fatalf("physical LAN address dropped as overlay: candidates %v", got)
	}

	// The same with the tunnel's own address known, and a hub route that
	// covers everything (a config without AllowedIPs): only the overlay
	// address goes.
	if err := pair[0].dev.IpcSet("public_key=" + keyHex(key[:]) + "\nupdate_only=true\nallowed_ip=0.0.0.0/0\n"); err != nil {
		t.Fatal(err)
	}
	pair[0].dev.SetOwnAddresses([]netip.Prefix{netip.MustParsePrefix("10.6.0.9/16")})
	ifaces = []p2pLocalInterface{{name: "en0", flags: net.FlagUp, ips: []net.IP{
		net.IPv4(192, 168, 1, 20).To4(), net.IPv4(10, 6, 0, 9).To4(), net.IPv4(10, 6, 0, 10).To4(),
	}}}
	dropOverlayAddrs(ifaces, client.overlayAddr)
	got := filterLocalCandidates(nil, nil, ifaces, "", 51820)
	if len(got) != 2 || !got[0].IP.Equal(net.IPv4(192, 168, 1, 20)) || !got[1].IP.Equal(net.IPv4(10, 6, 0, 10)) {
		t.Fatalf("candidates %v, want the LAN address and 10.6.0.10 (not this tunnel's)", got)
	}
}

// The sweep is documented as at most p2pSweepMaxPerEpoch per epoch, but the
// epoch starts on the RegisterAck before the peer list arrives, and
// handlePeerList queued every new P2P-capable peer with no cap.
func TestReviewSweepCapBypassedOnFirstPeerList(t *testing.T) {
	client := newPhase1Client(t)
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	ids := make([]uint32, 0, 200)
	for i := uint32(1); i <= 200; i++ {
		ids = append(ids, i)
	}
	client.handlePeerList(&P2PMessage{Payload: peerListOf(ids...)})
	client.mu.RLock()
	queued := len(client.sweep)
	client.mu.RUnlock()
	if queued > p2pSweepMaxPerEpoch {
		t.Fatalf("first peer list queued %d idle punches, cap is %d per epoch", queued, p2pSweepMaxPerEpoch)
	}
}

// One budget per epoch for every punch no traffic asked for: the pre-warm,
// the sweep, re-punches after network.changed calls that moved nothing and
// reconnected peers all spend from it; traffic does not.
func TestIdlePunchBudgetIsSharedPerEpoch(t *testing.T) {
	client := newPhase1Client(t)
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	ids := make([]uint32, 0, 200)
	for i := uint32(1); i <= 200; i++ {
		ids = append(ids, i)
	}
	client.handlePeerList(&P2PMessage{Payload: peerListOf(ids...)})
	client.SetPrewarmPeers([]NoisePublicKey{testPublicKey(150)})

	punched := map[uint32]int{}
	drain := func() {
		for len(client.attemptQueue) > 0 {
			id := <-client.attemptQueue
			punched[id]++
			client.tryP2PByID(id) // trying: not asked again
		}
	}
	now := time.Now()
	client.prewarm(now)
	drain()
	if punched[150] != 1 {
		t.Fatalf("the pre-warm did not punch the exit node first: %v", punched)
	}
	for i := 0; i < 400; i++ {
		// Path updates that move nothing (Android: one per net_handle).
		if i%20 == 0 {
			client.mu.Lock()
			for _, peer := range client.peers {
				if peer.State == P2PStateTrying {
					peer.State = P2PStateFailed
				}
			}
			client.mu.Unlock()
			client.NetworkChanged()
		}
		now = now.Add(p2pMaintenanceInterval + p2pPairRetryHold)
		client.sweepTick(now)
		drain()
	}
	total := 0
	for _, n := range punched {
		total += n
	}
	client.mu.RLock()
	epoch := client.epoch
	client.mu.RUnlock()
	if epoch != 1 {
		t.Fatalf("epoch %d: path updates that moved nothing started epochs", epoch)
	}
	if total > p2pSweepMaxPerEpoch {
		t.Fatalf("%d punches without traffic in one epoch, budget %d", total, p2pSweepMaxPerEpoch)
	}

	// Traffic is not budgeted: a packet to a listed peer still asks.
	client.mu.Lock()
	peer := client.peers[200]
	peer.State = P2PStateDiscovered
	peer.punchRequestedAt = time.Time{}
	peer.LastUsed = time.Time{}
	client.attemptGates[200].Store(0)
	client.rebuildIndexesLocked()
	client.mu.Unlock()
	client.ObserveDestination(net.IPv4(10, 6, 0, 200).To4())
	if len(client.attemptQueue) != 1 {
		t.Fatal("traffic to a peer did not ask for a punch once the budget was spent")
	}

	// A new epoch refills it.
	client.mu.Lock()
	client.startEpochLocked(now, "woke from sleep")
	left := client.idleLeftLocked()
	client.mu.Unlock()
	if left != p2pSweepMaxPerEpoch {
		t.Fatalf("a new epoch left %d of the budget", left)
	}
}

// sameCandidateNetworks keeps an IPv6 rotation inside one /64 from counting
// as a move, but NetworkChanged first calls register(), which compares the
// announced candidates exactly (equalUDPAddrs, since removed) and starts a new epoch. The
// new epoch voids the 30-minute pair hold, so every failed pair is swept
// again after a temporary-address rotation.
func TestReviewIPv6RotationStillStartsEpoch(t *testing.T) {
	client := newPhase1Client(t)
	v4 := net.UDPAddr{IP: net.IPv4(192, 168, 1, 20).To4(), Port: 51820}
	v6 := net.UDPAddr{IP: net.ParseIP("2001:db8:1:2:aaaa::1"), Port: 51820}
	client.localCandidates = func(int) []net.UDPAddr { return []net.UDPAddr{v4, v6} }
	client.register()
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.NetworkChanged() // baseline for netChangeCandidates
	client.mu.RLock()
	before := client.epoch
	client.mu.RUnlock()

	v6 = net.UDPAddr{IP: net.ParseIP("2001:db8:1:2:bbbb::2"), Port: 51820}
	if moved := client.NetworkChanged(); moved {
		t.Fatal("rotation counted as a move")
	}
	client.mu.RLock()
	after := client.epoch
	client.mu.RUnlock()
	if after != before {
		t.Fatalf("a same-/64 IPv6 rotation started epoch %d -> %d (pair hold voided)", before, after)
	}

	// Reordered candidates are the same networks too; a new /64 is not.
	client.localCandidates = func(int) []net.UDPAddr { return []net.UDPAddr{v6, v4} }
	client.register()
	client.mu.RLock()
	reordered := client.epoch
	client.mu.RUnlock()
	if reordered != before {
		t.Fatalf("reordered candidates started epoch %d -> %d", before, reordered)
	}
	v6 = net.UDPAddr{IP: net.ParseIP("2001:db8:9:9::2"), Port: 51820}
	client.localCandidates = func(int) []net.UDPAddr { return []net.UDPAddr{v4, v6} }
	if !client.CandidatesMoved() {
		t.Fatal("a new /64 was not reported as a move")
	}
	client.mu.Lock()
	client.epochAt = client.epochAt.Add(-p2pEpochMinGap) // the move comes later
	client.mu.Unlock()
	if !client.NetworkChanged() {
		t.Fatal("a new /64 was not a move")
	}
	client.mu.RLock()
	moved := client.epoch
	client.mu.RUnlock()
	if moved == before {
		t.Fatal("a move started no epoch")
	}
	if client.CandidatesMoved() {
		t.Fatal("the same network reported as moved again")
	}
}

func keyHex(b []byte) string {
	const digits = "0123456789abcdef"
	out := make([]byte, 0, 2*len(b))
	for _, c := range b {
		out = append(out, digits[c>>4], digits[c&15])
	}
	return string(out)
}
