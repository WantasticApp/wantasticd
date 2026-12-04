package device

import (
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func testUDP(s string) net.UDPAddr {
	addr, err := net.ResolveUDPAddr("udp", s)
	if err != nil {
		panic(err)
	}
	return normalizeUDPAddr(*addr)
}

func testPublicKey(seed byte) NoisePublicKey {
	priv := testNoisePrivateKey(seed)
	return priv.publicKey()
}

func registerAck(id uint32, observed net.UDPAddr) *P2PMessage {
	msg := &P2PMessage{Subtype: P2PSubtypeRegisterAck, TargetID: id}
	msg.SetObservedAddr(&observed)
	return msg
}

// newPhase1Client is a client on a device with no peers: messages to the
// coordinator go nowhere.
func newPhase1Client(t *testing.T) *P2PClient {
	t.Helper()
	client := NewP2PClient(&Device{log: NewLogger(LogLevelSilent, "")})
	t.Cleanup(client.Close)
	return client
}

// The peer list is polled once a minute, and once after every RegisterAck,
// instead of every 5 s.
func TestPeerListPolledEveryMinuteAndAfterRegister(t *testing.T) {
	client := newPhase1Client(t)
	now := time.Now()
	if !client.peerListDue(now) {
		t.Fatal("no poll before the first one")
	}
	client.requestPeerList()
	polled := client.lastPeerList.Load()
	if client.peerListDue(time.Unix(0, polled).Add(p2pMaintenanceInterval)) {
		t.Fatal("poll due one maintenance tick later")
	}
	if client.peerListDue(time.Unix(0, polled).Add(p2pPeerListInterval - time.Millisecond)) {
		t.Fatal("poll due before a minute")
	}
	if !client.peerListDue(time.Unix(0, polled).Add(p2pPeerListInterval)) {
		t.Fatal("no poll after a minute")
	}
	client.lastPeerList.Store(0)
	client.handleRegisterAck(registerAck(7, testUDP("203.0.113.5:40000")))
	if client.lastPeerList.Load() == 0 {
		t.Fatal("RegisterAck did not poll the peer list")
	}
}

// The coordinator answers a request for an offline, unknown or not
// permitted target with an empty, keyless relay. No punch happened: the pair
// keeps its attempt budget and the peer's endpoints, but backs off as
// before so the coordinator is not asked again at once.
func TestKeylessRelayCostsNoAttempt(t *testing.T) {
	client := newPhase1Client(t)
	key := testPublicKey(0x31)
	observed := testUDP("198.51.100.20:41000")
	client.peers[42] = &DiscoveredPeer{
		ID: 42, PublicKey: key, P2PCapable: true, State: P2PStateTrying,
		ObservedAddr: observed, PunchAttempts: 1, AssignedIP: net.IPv4(10, 255, 0, 42).To4(),
	}
	client.attemptGates[42] = new(atomic.Int64)

	client.handlePunchRelay(&P2PMessage{Subtype: P2PSubtypePunchRelay, TargetID: 42})

	peer := client.peers[42]
	if peer.State != P2PStateFailed || peer.PunchAttempts != 1 || peer.declines != 1 {
		t.Fatalf("state=%v attempts=%d declines=%d, want failed/1/1", peer.State, peer.PunchAttempts, peer.declines)
	}
	if !equalUDPAddr(peer.ObservedAddr, observed) {
		t.Fatalf("keyless relay cleared the peer's endpoint: %v", peer.ObservedAddr)
	}
	// Same retry time as the previous code, which counted it as an attempt.
	if got, want := client.attemptGates[42].Load(), peer.LastUsed.Add(p2pRetryDelay(2)).UnixNano(); got != want {
		t.Fatalf("retry gate %v, want %v", time.Unix(0, got), time.Unix(0, want))
	}
	// The attempt budget is intact: a port-preserving side still sprays.
	session := &P2PSession{ObservedAddr: observed, LocalAddr: testUDP("10.0.0.2:51820")}
	if plan := planPunch(session, natClassPreserving, peer.PunchAttempts); len(plan.spray) == 0 {
		t.Fatal("a declined request used up the spray budget")
	}
	// A decline for a peer never seen creates no entry.
	client.handlePunchRelay(&P2PMessage{Subtype: P2PSubtypePunchRelay, TargetID: 99})
	if client.peers[99] != nil {
		t.Fatal("keyless relay created a peer entry")
	}
}

// A relay without a usable endpoint (the coordinator has not observed the
// peer yet, the startup race) is not a failed attempt either.
func TestEmptyRelayCostsNoAttempt(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	key := testPublicKey(0x32)
	client.peers[43] = &DiscoveredPeer{ID: 43, PublicKey: key, P2PCapable: true, State: P2PStateTrying}
	client.attemptGates[43] = new(atomic.Int64)

	msg := &P2PMessage{Subtype: P2PSubtypePunchRelay, TargetID: 43, Nonce: [8]byte{4, 3}}
	copy(msg.PublicKey[:], key[:])
	msg.Payload = AppendP2PCandidatePayload(net.IPv4(10, 255, 0, 43).To4(), nil)
	client.handlePunchRelay(msg)

	peer := client.peers[43]
	if peer.State != P2PStateFailed || peer.PunchAttempts != 0 {
		t.Fatalf("state=%v attempts=%d, want failed without an attempt", peer.State, peer.PunchAttempts)
	}
	if _, held := client.pairMemory[key]; held {
		t.Fatal("empty relay holds the pair")
	}
	if got, want := client.attemptGates[43].Load(), peer.LastUsed.Add(p2pRetryBaseDelay).UnixNano(); got != want {
		t.Fatalf("retry gate %v, want the base delay %v", time.Unix(0, got), time.Unix(0, want))
	}
}

// After a failed punch the pair is not tried again until this side's
// network epoch changes, the peer's endpoint changes, or 30 minutes pass.
func TestFailedPunchHoldsPairUntilEpochOrPeerMove(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	key := testPublicKey(0x33)
	observed := testUDP("198.51.100.21:41000")
	setup := func() (*DiscoveredPeer, time.Time) {
		peer := &DiscoveredPeer{
			ID: 44, PublicKey: key, P2PCapable: true, State: P2PStateTrying,
			ObservedAddr: observed, AssignedIP: net.IPv4(10, 255, 0, 44).To4(),
		}
		session := &P2PSession{TargetID: 44, TargetPubKey: key, ObservedAddr: observed, done: make(chan struct{})}
		client.mu.Lock()
		client.peers[44] = peer
		client.attemptGates[44] = new(atomic.Int64)
		client.sessions[44] = session
		now := time.Now()
		if !client.failPunchSessionIfCurrentLocked(peer, session, now) {
			t.Fatal("session not failed")
		}
		client.mu.Unlock()
		return peer, now
	}

	peer, failedAt := setup()
	client.mu.Lock()
	hold := client.retryAtLocked(peer)
	client.mu.Unlock()
	if want := failedAt.Add(p2pPairRetryHold); !hold.Equal(want) {
		t.Fatalf("retry at %v, want %v", hold, want)
	}
	if client.attemptGates[44].Load() != hold.UnixNano() {
		t.Fatal("traffic gate does not hold the pair")
	}
	if client.tryP2PByID(44) || peer.State != P2PStateFailed {
		t.Fatal("pair retried in the same epoch")
	}

	// The peer's endpoint moved: its NAT changed, try again soon.
	client.mu.Lock()
	peer.ObservedAddr = testUDP("198.51.100.21:41007")
	moved := client.retryAtLocked(peer)
	peer.ObservedAddr = observed
	client.mu.Unlock()
	if !moved.Before(failedAt.Add(time.Minute)) {
		t.Fatalf("peer moved, retry still at %v", moved)
	}

	// 30 minutes later.
	client.mu.Lock()
	result := client.pairMemory[key]
	result.failedAt = failedAt.Add(-p2pPairRetryHold)
	client.pairMemory[key] = result
	peer.LastUsed = result.failedAt
	late := client.retryAtLocked(peer)
	client.mu.Unlock()
	if late.After(time.Now()) {
		t.Fatalf("pair still held after %s", p2pPairRetryHold)
	}

	// A new epoch on this side releases the hold and the gate at once.
	peer, _ = setup()
	client.mu.Lock()
	peer.LastUsed = time.Now().Add(-time.Minute)
	client.startEpochLocked(time.Now(), "test")
	released := client.retryAtLocked(peer)
	gate := client.attemptGates[44].Load()
	client.mu.Unlock()
	if released.After(time.Now()) || gate > time.Now().UnixNano() || peer.PunchAttempts != 0 {
		t.Fatalf("new epoch: retry at %v gate %v attempts %d", released, time.Unix(0, gate), peer.PunchAttempts)
	}
}

// The epoch moves when the coordinator observes a new address, when the
// device wakes from sleep and when it grows old; each epoch punches the exit
// node and peers with a recent direct path once the peer list is known.
func TestEpochStartsAndPrewarms(t *testing.T) {
	client := newPhase1Client(t)
	exitKey := testPublicKey(0x34)
	recentKey := testPublicKey(0x35)
	idleKey := testPublicKey(0x36)
	client.SetPrewarmPeers([]NoisePublicKey{exitKey})
	client.mu.Lock()
	client.noteDirectPeerLocked(recentKey, time.Now().Add(-time.Hour))
	client.noteDirectPeerLocked(idleKey, time.Now().Add(-2*p2pRecentPeerWindow))
	client.mu.Unlock()

	client.handleRegisterAck(registerAck(7, testUDP("203.0.113.5:40000")))
	if client.epoch != 1 || !client.prewarmDue {
		t.Fatalf("epoch %d prewarm %v after the first RegisterAck", client.epoch, client.prewarmDue)
	}
	client.handleRegisterAck(registerAck(7, testUDP("203.0.113.5:40000")))
	if client.epoch != 1 {
		t.Fatal("unchanged observed address started an epoch")
	}

	// Nothing to punch before the peer list is known.
	client.prewarm(time.Now())
	if len(client.attemptQueue) != 0 || !client.prewarmDue {
		t.Fatal("pre-warm ran without a peer list")
	}
	// The peer list arrives (in chunks); the next maintenance tick punches
	// the exit node and the recent peer.
	for id, key := range map[uint32]NoisePublicKey{51: exitKey, 52: recentKey, 53: idleKey} {
		client.handlePeerList(&P2PMessage{Payload: testPeerListPayloadWithKey(id, key)})
	}
	client.prewarm(time.Now())
	queued := map[uint32]bool{}
	for len(client.attemptQueue) > 0 {
		queued[<-client.attemptQueue] = true
	}
	if !queued[51] || !queued[52] || queued[53] || len(queued) != 2 {
		t.Fatalf("pre-warmed %v, want the exit node 51 and the recent peer 52", queued)
	}
	if client.prewarmDue {
		t.Fatal("pre-warm repeated within the epoch")
	}

	client.handleRegisterAck(registerAck(7, testUDP("203.0.113.5:40011")))
	if client.epoch != 1 || client.epochDeferred == "" {
		t.Fatalf("a rebind within %s: epoch %d, deferred %q", p2pEpochMinGap, client.epoch, client.epochDeferred)
	}
	gapEnd := client.epochAt.Add(p2pEpochMinGap)
	client.maintainEpoch(gapEnd.Add(-p2pMaintenanceInterval), gapEnd)
	if client.epoch != 2 || client.epochDeferred != "" {
		t.Fatal("NAT rebind did not start an epoch")
	}
	now := time.Now()
	client.maintainEpoch(now.Add(-p2pMaintenanceInterval), now)
	if client.epoch != 2 {
		t.Fatal("an ordinary tick started an epoch")
	}
	client.reregister.Store(false)
	client.maintainEpoch(now.Add(-5*time.Minute), now)
	if client.epoch != 3 || !client.reregister.Load() {
		t.Fatalf("wake from sleep: epoch %d reregister %v", client.epoch, client.reregister.Load())
	}
	client.maintainEpoch(now, now.Add(p2pEpochMaxAge))
	if client.epoch != 4 {
		t.Fatal("an old epoch did not end")
	}
}

// Field case: a port mapping appears between the last Register and a punch.
// The punch request waits for a new Register's RegisterAck, so the relay the
// peer gets describes this side as it classifies itself, and the two sides
// pick complementary roles.
func TestPunchWaitsForRegisterWhenCandidatesChanged(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	observed := testUDP("203.0.113.5:40000")
	client.register()
	client.handleRegisterAck(registerAck(7, observed))
	key := testPublicKey(0x37)
	addPeer := func(id uint32) {
		client.mu.Lock()
		client.peers[id] = &DiscoveredPeer{ID: id, PublicKey: key, P2PCapable: true, State: P2PStateDiscovered,
			AssignedIP: net.IPv4(10, 255, 0, byte(id)).To4()}
		client.attemptGates[id] = new(atomic.Int64)
		client.mu.Unlock()
	}

	addPeer(60)
	if !client.tryP2PByID(60) || len(client.pendingPunch) != 0 {
		t.Fatalf("unchanged view: pending %v, want the request sent at once", client.pendingPunch)
	}

	mapping := testUDP("203.0.113.5:51820")
	client.SetExtraCandidates([]net.UDPAddr{mapping})
	registeredBefore := client.lastRegister.Load()
	addPeer(61)
	if !client.tryP2PByID(61) {
		t.Fatal("attempt refused")
	}
	if _, waiting := client.pendingPunch[61]; !waiting || client.lastRegister.Load() == registeredBefore {
		t.Fatalf("changed candidates: pending %v, re-registered %v", client.pendingPunch, client.lastRegister.Load() != registeredBefore)
	}
	// A second attempt while the Register is unanswered waits without
	// registering again.
	registered := client.lastRegister.Load()
	addPeer(62)
	client.tryP2PByID(62)
	if _, waiting := client.pendingPunch[62]; !waiting || client.lastRegister.Load() != registered {
		t.Fatal("second attempt did not wait for the same RegisterAck")
	}
	client.handleRegisterAck(registerAck(7, observed))
	if len(client.pendingPunch) != 0 {
		t.Fatalf("RegisterAck left requests pending: %v", client.pendingPunch)
	}

	// Roles: this side and the peer derive this side's class from the same
	// data, the coordinator's copy of what was just registered.
	client.mu.RLock()
	self := client.selfNATLocked()
	client.mu.RUnlock()
	if self != natClassMapped {
		t.Fatalf("self class %s, want port-mapped after the mapping was registered", self)
	}
	viewer := NewP2PClient(pair[1].dev)
	defer viewer.Close()
	aboutSelf := peerViewOf(t, viewer, client, net.IPv4(10, 255, 0, 7))
	hardPeer := planPunch(aboutSelf, natClassRewriting, 0)
	if hardPeer.peer != self || hardPeer.reflexiveDelay != 0 {
		t.Fatalf("peer sees this side as %s (delay %s), this side sees itself as %s", hardPeer.peer, hardPeer.reflexiveDelay, self)
	}
	towardsHard := planPunch(&P2PSession{ObservedAddr: testUDP("112.96.1.1:30007"), LocalAddr: testUDP("10.42.0.9:51820")}, self, 0)
	if len(towardsHard.spray) != 0 {
		t.Fatal("port-mapped side sprays")
	}
}

func TestPunchScheduleFollowsRung4(t *testing.T) {
	schedule := punchSchedule(0)
	want := []time.Duration{0, 50, 100, 150, 200, 300, 450, 700, 1000, 1500, 2000}
	if len(schedule) != len(want) {
		t.Fatalf("schedule %v", schedule)
	}
	for i, ms := range want {
		if schedule[i] != ms*time.Millisecond {
			t.Fatalf("round %d at %s, want %dms", i, schedule[i], ms)
		}
	}
	rounds := 0
	for punchRoundOffset(schedule, rounds) < p2pPunchTimeout {
		rounds++
	}
	if rounds != 20 || p2pPunchTimeout != 12*time.Second {
		t.Fatalf("%d rounds in %s, want 20 in 12s", rounds, p2pPunchTimeout)
	}
	if got := punchRoundOffset(schedule, len(schedule)); got != 3*time.Second {
		t.Fatalf("first late round at %s", got)
	}

	held := punchSchedule(p2pHardSideDelay)
	if len(held) != len(want)+1 || held[6] != p2pHardSideDelay || held[5] != 300*time.Millisecond {
		t.Fatalf("hard side schedule %v", held)
	}

	// Ten primary targets, the second and third public (held).
	heldTargets := make([]bool, 12)
	heldTargets[1], heldTargets[2] = true, true
	if got := punchRoundTargets(nil, 0, 0, 12, 10, false, nil, 0); len(got) != p2pFirstRoundTargets {
		t.Fatalf("first round sends %v", got)
	}
	if got := punchRoundTargets(nil, p2pFirstRounds, 300*time.Millisecond, 12, 10, true, nil, 0); len(got) != 12 {
		t.Fatalf("later round sends %v", got)
	}
	if got := punchRoundTargets(nil, 0, 0, 12, 10, false, heldTargets, p2pHardSideDelay); len(got) != 3 || got[1] != 3 {
		t.Fatalf("hard side's first round sends %v, want LAN and IPv6 only", got)
	}
	if got := punchRoundTargets(nil, 6, p2pHardSideDelay, 12, 10, false, heldTargets, p2pHardSideDelay); len(got) != 10 {
		t.Fatalf("hard side at %s sends %v", p2pHardSideDelay, got)
	}
}

// A host with many interface addresses still sends its reflexive, mapped
// and IPv6 candidates in the first rounds.
func TestFirstRoundTargetsCoverEachKind(t *testing.T) {
	observed := testUDP("198.51.100.7:40000")
	targets := []net.UDPAddr{
		testUDP("[2001:db8::7]:51820"), testUDP("[2001:db8::8]:51820"),
		testUDP("192.168.1.2:51820"), testUDP("192.168.2.2:51820"), testUDP("10.0.0.2:51820"),
		testUDP("172.16.0.2:51820"), observed, testUDP("198.51.100.7:51820"),
	}
	prioritizeFirstRoundTargets(targets, observed)
	first := map[string]bool{}
	for _, target := range targets[:p2pFirstRoundTargets] {
		first[target.String()] = true
	}
	for _, want := range []string{"[2001:db8::7]:51820", "192.168.1.2:51820", observed.String(), "198.51.100.7:51820"} {
		if !first[want] {
			t.Fatalf("first rounds %v miss %s", targets[:p2pFirstRoundTargets], want)
		}
	}
	if len(targets) != 8 {
		t.Fatalf("targets lost: %v", targets)
	}
}

func TestSendBucketPacesAgentAt100pps(t *testing.T) {
	var bucket p2pSendBucket
	now := time.Unix(1000, 0)
	for i := 0; i < p2pSendBurst; i++ {
		if wait := bucket.reserve(now); wait != 0 {
			t.Fatalf("send %d of the burst waits %s", i, wait)
		}
	}
	if wait := bucket.reserve(now); wait != time.Second/p2pSendRate {
		t.Fatalf("first send past the burst waits %s", wait)
	}
	// 100 queued sends take a second more.
	var wait time.Duration
	for i := 0; i < p2pSendRate; i++ {
		wait = bucket.reserve(now)
	}
	if wait < time.Second || wait > time.Second+2*time.Second/p2pSendRate {
		t.Fatalf("100 sends past the burst end after %s", wait)
	}
	// Idle time refills at most the burst.
	later := now.Add(time.Hour)
	for i := 0; i < p2pSendBurst; i++ {
		bucket.reserve(later)
	}
	if wait := bucket.reserve(later); wait == 0 {
		t.Fatal("bucket refilled beyond its burst")
	}
}

// hubRelay is the punch relay the coordinator sends a peer about a device
// whose last Register was register, as the Phase 0 hub builds it
// (ISPApp-TunnelHub coordinator.go: nextLocalAddr,
// collectCoordinatorCandidateAddrs, punchParty.relay). Both messages cross
// the wire encoding.
func hubRelay(register *P2PMessage, id uint32, assignedIP net.IP, observed net.UDPAddr, nonce [8]byte) *P2PMessage {
	register = DecodeP2PMessage(register.Encode())
	assigned := assignedIP.To4()
	var local net.UDPAddr
	if register.LocalPort != 0 {
		if addr := normalizeUDPAddr(register.LocalAddr()); isUsablePunchAddr(addr) && !isAssignedOverlayAddr(addr, assigned) {
			local = addr
		}
	}
	var candidates []net.UDPAddr
	appendPunchCandidate(&candidates, observed, assigned)
	appendPunchCandidate(&candidates, local, assigned)
	for _, candidate := range DecodeP2PCandidatePayload(register.Payload, 0) {
		appendPunchCandidate(&candidates, candidate, assigned)
	}
	relay := &P2PMessage{
		Subtype:  P2PSubtypePunchRelay,
		TargetID: id,
		Nonce:    nonce,
		Payload:  AppendP2PCandidatePayload(append(net.IP(nil), assigned...), candidates),
	}
	copy(relay.PublicKey[:], register.PublicKey[:])
	if isUsablePunchAddr(local) {
		relay.SetLocalAddr(&local)
	}
	if isUsablePunchAddr(observed) && isPublicInternetPunchAddr(observed) {
		relay.SetObservedAddr(&observed)
	}
	return DecodeP2PMessage(relay.Encode())
}

// peerViewOf sends device's last Register through hubRelay to peer's
// handlePunchRelay and returns what peer then knows about device. peer is
// never started, so its punch job only queues.
func peerViewOf(t *testing.T, peer, device *P2PClient, assignedIP net.IP) *P2PSession {
	t.Helper()
	device.mu.RLock()
	register := device.registerMessage(device.registered, device.localAddr)
	observed := device.observedAddr
	device.mu.RUnlock()
	const id = 900
	peer.mu.Lock()
	peer.discardSessionLocked(id)
	delete(peer.peers, id)
	peer.mu.Unlock()
	peer.handlePunchRelay(hubRelay(register, id, assignedIP, observed, [8]byte{9, 0, 0}))
	peer.mu.RLock()
	defer peer.mu.RUnlock()
	about := peer.peers[id]
	if about == nil || !about.PublicKey.Equals(device.myPublicKey) {
		t.Fatal("peer kept no entry for the relayed device")
	}
	return &P2PSession{ObservedAddr: about.ObservedAddr, LocalAddr: about.LocalAddr,
		CandidateAddrs: append([]net.UDPAddr(nil), about.CandidateAddrs...), AssignedIP: about.AssignedIP}
}

// Each side computes both roles; the two agree only if this side classifies
// itself from exactly what the coordinator relays about it. A device whose
// only addresses are filtered out (carrier-NAT or CLAT space, no IPv6)
// registers no candidate and an unspecified local address, which the
// coordinator drops: the peer sees it as unknown, so it must too, instead
// of spraying and expecting the peer to hold back.
func TestSelfClassMatchesCoordinatorRelay(t *testing.T) {
	pair := genTestPair(t, false)
	peer := NewP2PClient(pair[0].dev)
	defer peer.Close()
	listen := 51820
	public := testUDP("203.0.113.5:51820")
	for _, tc := range []struct {
		name       string
		registered []net.UDPAddr
		observed   net.UDPAddr
		want       natClass
	}{
		{"no candidates", nil, public, natClassUnknown},
		{"LAN, port kept", []net.UDPAddr{testUDP("10.0.0.2:51820")}, public, natClassPreserving},
		{"LAN, port rewritten", []net.UDPAddr{testUDP("10.0.0.2:51820")}, testUDP("203.0.113.5:40000"), natClassRewriting},
		{"port mapping", []net.UDPAddr{testUDP("10.0.0.2:51820"), public}, testUDP("203.0.113.5:40000"), natClassMapped},
		{"public interface", []net.UDPAddr{public}, public, natClassPublic},
	} {
		t.Run(tc.name, func(t *testing.T) {
			device := newPhase1Client(t)
			device.myPublicKey = testPublicKey(0x40)
			device.mu.Lock()
			device.registered = tc.registered
			device.localAddr = net.UDPAddr{IP: net.IPv4zero, Port: listen}
			if len(tc.registered) > 0 {
				device.localAddr = tc.registered[0]
			}
			device.observedAddr = tc.observed
			self := device.selfNATLocked()
			device.mu.Unlock()

			view := peerViewOf(t, peer, device, net.IPv4(10, 255, 0, 40))
			seen := classifyNAT(view.ObservedAddr, view.LocalAddr, view.CandidateAddrs)
			if self != tc.want || seen != self {
				t.Fatalf("device classifies itself %s, the peer sees %s; want %s", self, seen, tc.want)
			}
		})
	}
}

// phase0Window is the Phase 0 hub's punchWindowLocked for one pair: the
// first request opens an 18 s window and relays to both sides; the other
// side joining gets relays too; a repeat from a side already relayed in the
// window gets no answer at all.
type phase0Window struct {
	mu        sync.Mutex
	expires   time.Time
	requested [2]bool
}

func (w *phase0Window) request(side int, at time.Time) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	if at.Before(w.expires) {
		if w.requested[side] {
			return false
		}
		w.requested[side] = true
		return true
	}
	w.expires = at.Add(18 * time.Second)
	w.requested = [2]bool{}
	w.requested[side] = true
	return true
}

func (w *phase0Window) wouldAnswer(side int, at time.Time) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return !at.Before(w.expires) || !w.requested[side]
}

// The coordinator answers a second request from the same side inside its
// punch window with nothing. A retry asked for inside it would sit unanswered
// until the stall check (30 s) and back off as a decline, so every retry
// gate waits the window out: after an empty relay (the startup race), a
// full punch queue, and a punch timeout whose hold a new epoch released.
func TestRetryWaitsOutCoordinatorPunchWindow(t *testing.T) {
	if p2pCoordinatorWindow != 18*time.Second {
		t.Fatalf("window %s, want the hub's coordinatorPunchNonceTTL (18s)", p2pCoordinatorWindow)
	}
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	client.register()
	client.handleRegisterAck(registerAck(7, testUDP("203.0.113.5:40000")))
	key := testPublicKey(0x41)
	client.mu.Lock()
	client.peers[70] = &DiscoveredPeer{ID: 70, PublicKey: key, P2PCapable: true, State: P2PStateDiscovered,
		AssignedIP: net.IPv4(10, 255, 0, 70).To4()}
	client.attemptGates[70] = new(atomic.Int64)
	client.mu.Unlock()
	hub := &phase0Window{}

	if !client.tryP2PByID(70) || len(client.pendingPunch) != 0 {
		t.Fatal("punch request not sent")
	}
	peer := client.peers[70]
	requestedAt := peer.punchRequestedAt
	if requestedAt.IsZero() || !hub.request(0, requestedAt) {
		t.Fatal("request time not recorded")
	}
	// The relay names no endpoint of the peer yet.
	empty := &P2PMessage{Subtype: P2PSubtypePunchRelay, TargetID: 70, Nonce: [8]byte{7}}
	copy(empty.PublicKey[:], key[:])
	empty.Payload = AppendP2PCandidatePayload(net.IPv4(10, 255, 0, 70).To4(), nil)
	client.handlePunchRelay(empty)
	if peer.State != P2PStateFailed || peer.PunchAttempts != 0 {
		t.Fatalf("state=%v attempts=%d", peer.State, peer.PunchAttempts)
	}
	gate := time.Unix(0, client.attemptGates[70].Load())
	if hub.wouldAnswer(0, peer.LastUsed.Add(p2pRetryBaseDelay)) {
		t.Fatal("hub emulation answers a repeat inside its window")
	}
	if !hub.wouldAnswer(0, gate) || gate.Before(requestedAt.Add(p2pCoordinatorWindow)) {
		t.Fatalf("retry at +%s, inside the coordinator's window", gate.Sub(requestedAt))
	}
	if client.tryP2PByID(70) || peer.State != P2PStateFailed {
		t.Fatal("retried inside the coordinator's window")
	}

	// Punch timeout 12 s after the request, then a new epoch releases the
	// pair hold: the retry still waits for the window.
	session := &P2PSession{TargetID: 70, TargetPubKey: key, ObservedAddr: testUDP("198.51.100.70:41000"), done: make(chan struct{})}
	client.mu.Lock()
	peer.State = P2PStateTrying
	peer.punchRequestedAt = time.Now().Add(-p2pPunchTimeout)
	client.sessions[70] = session
	if !client.failPunchSessionIfCurrentLocked(peer, session, time.Now()) {
		t.Fatal("session not failed")
	}
	client.startEpochLocked(time.Now(), "test")
	gate = time.Unix(0, client.attemptGates[70].Load())
	want := peer.punchRequestedAt.Add(p2pCoordinatorWindow)
	client.mu.Unlock()
	if !gate.Equal(want) {
		t.Fatalf("after an epoch release retry at %v, want the window's end %v", gate, want)
	}

	// A decline opens no window on the hub: it backs off as before.
	client.mu.Lock()
	peer.State = P2PStateTrying
	peer.punchRequestedAt = time.Now()
	client.mu.Unlock()
	client.handlePunchRelay(&P2PMessage{Subtype: P2PSubtypePunchRelay, TargetID: 70})
	if got, want := client.attemptGates[70].Load(), peer.LastUsed.Add(p2pRetryDelay(peer.declines)).UnixNano(); got != want {
		t.Fatalf("decline retry at %v, want %v", time.Unix(0, got), time.Unix(0, want))
	}

	// The peer list resets a peer that moved; asking again right after a
	// request would go unanswered as well.
	client.mu.Lock()
	peer.State = P2PStateDiscovered
	peer.punchRequestedAt = time.Now()
	client.mu.Unlock()
	if client.tryP2PByID(70) || peer.State != P2PStateDiscovered {
		t.Fatal("moved peer asked for again inside the coordinator's window")
	}
	if gate := time.Unix(0, client.attemptGates[70].Load()); !gate.Equal(peer.punchRequestedAt.Add(p2pCoordinatorWindow)) {
		t.Fatalf("moved peer's gate %v", gate)
	}
}

// A punch request waiting on a Register whose RegisterAck was lost does
// not wait for the 30 s stall check: the next maintenance tick registers
// again, and that RegisterAck sends the request. The wait counts Registers,
// not wall-clock stamps, so a clock step cannot strand it.
func TestLostRegisterAckRegistersAgain(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	observed := testUDP("203.0.113.5:40000")
	client.register()
	client.handleRegisterAck(registerAck(7, observed))
	client.mu.Lock()
	client.peers[71] = &DiscoveredPeer{ID: 71, PublicKey: testPublicKey(0x42), P2PCapable: true, State: P2PStateDiscovered,
		AssignedIP: net.IPv4(10, 255, 0, 71).To4()}
	client.attemptGates[71] = new(atomic.Int64)
	client.mu.Unlock()

	client.SetExtraCandidates([]net.UDPAddr{testUDP("203.0.113.5:51820")})
	client.tryP2PByID(71)
	sent := client.registerSeq.Load()
	if _, waiting := client.pendingPunch[71]; !waiting {
		t.Fatal("request did not wait for the RegisterAck")
	}
	// That RegisterAck is lost.
	if client.registerDue(time.Now()) {
		t.Fatal("registered again before the RegisterAck could arrive")
	}
	client.mu.Lock()
	client.registerAt = time.Now().Add(-p2pRegisterAckWait)
	client.mu.Unlock()
	// The wall clock stepped back an hour meanwhile.
	client.lastRegister.Store(time.Now().Add(time.Hour).UnixNano())
	if !client.registerDue(time.Now()) {
		t.Fatal("lost RegisterAck: no new Register")
	}
	client.register()
	if client.registerSeq.Load() != sent+1 {
		t.Fatal("Register not sent")
	}
	client.handleRegisterAck(registerAck(7, observed))
	if len(client.pendingPunch) != 0 || client.peers[71].punchRequestedAt.IsZero() {
		t.Fatal("punch request not sent after the RegisterAck")
	}
	client.mu.RLock()
	acked := client.ackedSeq == client.registerSeq.Load()
	client.mu.RUnlock()
	if !acked {
		t.Fatal("RegisterAck not counted")
	}
	// A clock behind the last Register stamp does not hold the periodic one.
	client.lastRegister.Store(time.Now().Add(time.Hour).UnixNano())
	if !client.registerDue(time.Now()) {
		t.Fatal("periodic Register waits for the wall clock to catch up")
	}
	client.lastPeerList.Store(time.Now().Add(time.Hour).UnixNano())
	if !client.peerListDue(time.Now()) {
		t.Fatal("peer-list poll waits for the wall clock to catch up")
	}
}

// A relay pin or deny arriving while a request waits on its RegisterAck
// ends the attempt instead of sending the request.
func TestPinnedWhilePendingSendsNoPunchRequest(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	observed := testUDP("203.0.113.5:40000")
	client.register()
	client.handleRegisterAck(registerAck(7, observed))
	assigned := net.IPv4(10, 255, 0, 72).To4()
	client.mu.Lock()
	client.peers[72] = &DiscoveredPeer{ID: 72, PublicKey: testPublicKey(0x43), P2PCapable: true, State: P2PStateDiscovered,
		AssignedIP: assigned}
	client.attemptGates[72] = new(atomic.Int64)
	client.mu.Unlock()

	client.SetExtraCandidates([]net.UDPAddr{testUDP("203.0.113.5:51820")})
	client.tryP2PByID(72)
	if _, waiting := client.pendingPunch[72]; !waiting {
		t.Fatal("request did not wait for the RegisterAck")
	}
	client.ApplyRelayOnly(map[string]struct{}{denyKeyForIP(assigned): {}})
	client.handleRegisterAck(registerAck(7, observed))
	peer := client.peers[72]
	if !peer.punchRequestedAt.IsZero() || peer.State != P2PStateFailed {
		t.Fatalf("pinned peer: state %v, request sent %v", peer.State, !peer.punchRequestedAt.IsZero())
	}
	if client.attemptGates[72].Load() <= time.Now().UnixNano() {
		t.Fatal("pinned peer has no retry gate")
	}
}

// A new default-route source address (Wi-Fi to LTE, a new lease) is seen on
// the next maintenance tick, which registers again from the new route.
func TestDefaultRouteChangeIsDetected(t *testing.T) {
	client := newPhase1Client(t)
	if client.defaultRouteChanged() || client.defaultRouteChanged() {
		t.Fatal("route change reported without one")
	}
	client.mu.Lock()
	client.routeIP = net.IPv4(192, 0, 2, 99)
	client.mu.Unlock()
	if !client.defaultRouteChanged() {
		t.Fatal("new default-route source address not detected")
	}
	if client.defaultRouteChanged() {
		t.Fatal("one route change reported twice")
	}
}
