package device

import (
	"net"
	"sync/atomic"
	"testing"
	"time"
)

// TestNetworkChangeClearsBackoff checks that a path change lets failed
// peers try again on their next packet, and leaves working direct paths and
// running attempts alone while this device's candidates did not move.
func TestNetworkChangeClearsBackoff(t *testing.T) {
	client := newTestDiscoveryClient()
	client.attemptGates = map[uint32]*atomic.Int64{}
	now := time.Now()
	add := func(id uint32, state P2PState, attempts int) *DiscoveredPeer {
		peer := &DiscoveredPeer{
			ID: id, PublicKey: testNoisePublicKey(byte(id)), P2PCapable: true, State: state,
			AssignedIP: net.IPv4(10, 6, 0, byte(id)).To4(), PunchAttempts: attempts, LastUsed: now,
		}
		client.peers[id] = peer
		gate := new(atomic.Int64)
		gate.Store(now.Add(time.Minute).UnixNano())
		client.attemptGates[id] = gate
		return peer
	}
	failed := add(1, P2PStateFailed, 4)
	established := add(2, P2PStateEstablished, 0)
	trying := add(3, P2PStateTrying, 1)

	teardown, repunch := client.resetForNetworkChange(false, now)
	if len(teardown) != 0 || len(repunch) != 0 {
		t.Fatalf("unmoved candidates: teardown %d, repunch %v", len(teardown), repunch)
	}
	if failed.State != P2PStateDiscovered || failed.PunchAttempts != 0 || client.attemptGates[1].Load() != 0 {
		t.Fatalf("failed peer kept its backoff: state %v, attempts %d", failed.State, failed.PunchAttempts)
	}
	if established.State != P2PStateEstablished || trying.State != P2PStateTrying {
		t.Fatalf("unmoved candidates touched active peers: %v, %v", established.State, trying.State)
	}
	// The failed peer is back in the traffic-driven index, ready to fire.
	addr, _ := ipv4Netip(failed.AssignedIP)
	dest, ok := client.destinations.Load().byIP[addr]
	if !ok || dest.gate.Load() > time.Now().UnixNano() {
		t.Fatal("the failed peer's next packet would not try again")
	}
}

// TestNetworkChangeRepunchesDirectPaths checks that when the candidates
// moved, a direct path goes back to the relay and is punched again, and a
// running attempt starts over.
func TestNetworkChangeRepunchesDirectPaths(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	destination := pair[1].ip.AsSlice()
	relayPeer := pair[0].dev.allowedips.Lookup(destination)
	client.serverPeerKey = relayPeer.handshake.remoteStatic

	directKey := testNoisePublicKey(0x72)
	assignedIP := net.IP(destination)
	if err := client.prepareDirectPeer(directKey, assignedIP, "127.0.0.1:55556"); err != nil {
		t.Fatalf("prepare direct peer: %v", err)
	}
	if err := client.activateDirectPeer(directKey, assignedIP); err != nil {
		t.Fatalf("activate direct peer: %v", err)
	}
	client.mu.Lock()
	client.peers[5] = &DiscoveredPeer{
		ID: 5, PublicKey: directKey, AssignedIP: assignedIP, P2PCapable: true,
		State: P2PStateEstablished, EstablishedAt: time.Now(), RelayPeer: relayPeer,
	}
	client.peers[6] = &DiscoveredPeer{
		ID: 6, PublicKey: testNoisePublicKey(0x73), AssignedIP: net.IPv4(10, 6, 0, 6).To4(),
		P2PCapable: true, State: P2PStateTrying, LastUsed: time.Now(),
	}
	client.sessions[6] = &P2PSession{TargetID: 6, Nonce: [8]byte{6}, done: make(chan struct{})}
	client.sessionByNonce[[8]byte{6}] = client.sessions[6]
	client.rebuildIndexesLocked()
	client.mu.Unlock()

	teardown, repunch := client.resetForNetworkChange(true, time.Now())
	if len(teardown) != 1 || len(repunch) != 2 {
		t.Fatalf("moved candidates: teardown %d, repunch %v", len(teardown), repunch)
	}
	for _, td := range teardown {
		client.teardownDirect(td)
	}
	client.mu.RLock()
	state5, state6, session6 := client.peers[5].State, client.peers[6].State, client.sessions[6]
	client.mu.RUnlock()
	if state5 != P2PStateDiscovered || state6 != P2PStateDiscovered || session6 != nil {
		t.Fatalf("after the change: direct peer %v, attempt %v (session %v)", state5, state6, session6)
	}
	if pair[0].dev.LookupPeer(directKey) != nil || client.HasDirectPathToIP(pair[1].ip) {
		t.Fatal("the direct path survived the network change")
	}
	if got := pair[0].dev.allowedips.Lookup(destination); got != relayPeer {
		t.Fatal("the relay route was not restored")
	}
}

// TestNetworkChangedDetectsMove runs NetworkChanged end to end: unchanged
// candidates and a port-mapping update keep direct paths; moved candidates
// return them to the relay and queue new punches, even when the maintenance
// loop registered the new candidates before the change was reported.
func TestNetworkChangedDetectsMove(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	destination := pair[1].ip.AsSlice()
	relayPeer := pair[0].dev.allowedips.Lookup(destination)
	client.serverPeerKey = relayPeer.handshake.remoteStatic

	var local atomic.Pointer[[]net.UDPAddr]
	setLocal := func(addrs ...net.UDPAddr) { local.Store(&addrs) }
	client.localCandidates = func(int) []net.UDPAddr { return append([]net.UDPAddr(nil), (*local.Load())...) }
	setLocal(net.UDPAddr{IP: net.IPv4(192, 168, 1, 20).To4(), Port: 51820})

	directKey := testNoisePublicKey(0x74)
	assignedIP := net.IP(destination)
	if err := client.prepareDirectPeer(directKey, assignedIP, "127.0.0.1:55557"); err != nil {
		t.Fatalf("prepare direct peer: %v", err)
	}
	if err := client.activateDirectPeer(directKey, assignedIP); err != nil {
		t.Fatalf("activate direct peer: %v", err)
	}
	client.mu.Lock()
	client.peers[5] = &DiscoveredPeer{
		ID: 5, PublicKey: directKey, AssignedIP: assignedIP, P2PCapable: true,
		State: P2PStateEstablished, EstablishedAt: time.Now(), RelayPeer: relayPeer,
	}
	client.peers[6] = &DiscoveredPeer{
		ID: 6, PublicKey: testNoisePublicKey(0x75), AssignedIP: net.IPv4(10, 6, 0, 6).To4(),
		P2PCapable: true, State: P2PStateTrying, LastUsed: time.Now(),
	}
	client.sessions[6] = &P2PSession{TargetID: 6, Nonce: [8]byte{6}, done: make(chan struct{})}
	client.sessionByNonce[[8]byte{6}] = client.sessions[6]
	client.rebuildIndexesLocked()
	client.mu.Unlock()

	direct := func() bool {
		client.mu.RLock()
		defer client.mu.RUnlock()
		return client.peers[5].State == P2PStateEstablished
	}
	// The first call takes the baseline (Start does in the agent).
	if client.NetworkChanged() {
		t.Fatal("the first call reported a move")
	}
	if client.NetworkChanged() || !direct() {
		t.Fatal("unchanged candidates: reported a move or dropped the direct path")
	}
	client.SetExtraCandidates([]net.UDPAddr{{IP: net.IPv4(203, 0, 113, 7).To4(), Port: 41641}})
	if client.NetworkChanged() || !direct() {
		t.Fatal("a port-mapping update alone counted as a move")
	}
	if len(client.attemptQueue) != 0 {
		t.Fatalf("%d punches queued without a move", len(client.attemptQueue))
	}

	// The host moves, and the maintenance loop registers the new candidates
	// before network.changed arrives.
	setLocal(net.UDPAddr{IP: net.IPv4(10, 0, 0, 42).To4(), Port: 51820})
	client.register()
	if !client.NetworkChanged() {
		t.Fatal("a move registered by the maintenance loop first was not detected")
	}
	if direct() || pair[0].dev.LookupPeer(directKey) != nil || client.HasDirectPathToIP(pair[1].ip) {
		t.Fatal("the direct path survived the move")
	}
	if got := pair[0].dev.allowedips.Lookup(destination); got != relayPeer {
		t.Fatal("the relay route was not restored")
	}
	queued := map[uint32]bool{}
	for len(client.attemptQueue) > 0 {
		queued[<-client.attemptQueue] = true
	}
	if !queued[5] || !queued[6] || len(queued) != 2 {
		t.Fatalf("punches queued for %v; want peers 5 and 6", queued)
	}

	// A move reported without a registration in between.
	setLocal(net.UDPAddr{IP: net.IPv4(172, 20, 10, 2).To4(), Port: 51820})
	if !client.NetworkChanged() {
		t.Fatal("a move was not detected")
	}
	if client.NetworkChanged() {
		t.Fatal("the same network counted as a second move")
	}
}

func TestSameUDPAddrSet(t *testing.T) {
	a := []net.UDPAddr{{IP: net.IPv4(192, 168, 1, 2), Port: 51820}, {IP: net.ParseIP("2001:db8::2"), Port: 51820}}
	b := []net.UDPAddr{{IP: net.ParseIP("2001:db8::2"), Port: 51820}, {IP: net.IPv4(192, 168, 1, 2).To4(), Port: 51820}}
	if !sameUDPAddrSet(a, b) {
		t.Fatal("the same candidates in another order differ")
	}
	b[1].Port = 51821
	if sameUDPAddrSet(a, b) || sameUDPAddrSet(a, a[:1]) {
		t.Fatal("moved candidates compare equal")
	}
}
