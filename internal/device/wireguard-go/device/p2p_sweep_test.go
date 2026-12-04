package device

import (
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"
)

// peerListOf is a peer-list payload with one P2P-capable peer per key, at
// 10.6.0.<id> behind 203.0.113.<id>.
// allowSweep turns the idle sweep on as embedded mode and a hub that allows
// it (p2pCapIdleSweep) do.
func allowSweep(c *P2PClient) {
	c.sweepLocal.Store(true)
	c.hubSweep.Store(true)
}

func peerListOf(ids ...uint32) []byte {
	payload := make([]byte, 4+78*len(ids))
	binary.BigEndian.PutUint32(payload[:4], uint32(len(ids)))
	for i, id := range ids {
		o := 4 + 78*i
		key := testPublicKey(byte(id))
		binary.BigEndian.PutUint32(payload[o:], id)
		copy(payload[o+4:], key[:])
		copy(payload[o+36:], net.ParseIP("192.168.1.2").To16())
		binary.BigEndian.PutUint16(payload[o+52:], 51820)
		copy(payload[o+54:], net.IPv4(203, 0, 113, byte(id)).To16())
		binary.BigEndian.PutUint16(payload[o+70:], 40000)
		payload[o+72] = uint8(NATPortRestricted)
		payload[o+73] = 1
		copy(payload[o+74:o+78], net.IPv4(10, 6, 0, byte(id)).To4())
	}
	return payload
}

func drainAttempts(c *P2PClient) map[uint32]bool {
	got := map[uint32]bool{}
	for len(c.attemptQueue) > 0 {
		got[<-c.attemptQueue] = true
	}
	return got
}

// Field case (macOS app, 9 relayed peers, 0 direct): peers that exchange no
// traffic were never punched. The coordinator lists them; the idle sweep
// asks for each, at most p2pSweepPerTick per maintenance tick, without a
// single packet towards them.
func TestIdlePeersArePunchedWithoutTraffic(t *testing.T) {
	client := newPhase1Client(t)
	allowSweep(client)
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.handlePeerList(&P2PMessage{Payload: peerListOf(11, 12, 13)})
	drainAttempts(client) // the RegisterAck's pre-warm (nothing recent)

	now := time.Now()
	client.sweepTick(now)
	if got := drainAttempts(client); len(got) != 0 {
		t.Fatalf("punched %v before a newly listed peer's first retry time", got)
	}
	now = now.Add(p2pRetryBaseDelay + time.Second)
	client.sweepTick(now)
	first := drainAttempts(client)
	if len(first) != p2pSweepPerTick {
		t.Fatalf("first tick punched %v, want %d peers", first, p2pSweepPerTick)
	}
	// The attempts are running (tryP2PByID marks them trying).
	for id := range first {
		client.tryP2PByID(id)
	}
	client.sweepTick(now.Add(p2pMaintenanceInterval))
	second := drainAttempts(client)
	if len(second) != 1 {
		t.Fatalf("second tick punched %v, want the last idle peer", second)
	}
	for id := range second {
		if first[id] {
			t.Fatalf("peer %d punched twice", id)
		}
	}
	client.sweepTick(now.Add(2 * p2pMaintenanceInterval))
	if got := drainAttempts(client); len(got) != 0 || len(client.sweep) != 0 {
		t.Fatalf("third tick punched %v, %d still queued", got, len(client.sweep))
	}
}

// Before: a wake from sleep started an epoch whose pre-warm should punch the
// recently direct peers, but the same tick first marked their (now stale)
// direct paths failed with a fresh backoff, so the pre-warm refused them
// and spent itself. The tick now leaves them discovered and punches them at
// once.
func TestWakeFromSleepRepunchesStaleDirectPeers(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	destination := pair[1].ip.AsSlice()
	relayPeer := pair[0].dev.allowedips.Lookup(destination)
	client.serverPeerKey = relayPeer.handshake.remoteStatic

	directKey := testNoisePublicKey(0x76)
	assignedIP := net.IP(destination)
	if err := client.prepareDirectPeer(directKey, assignedIP, "127.0.0.1:55558"); err != nil {
		t.Fatal(err)
	}
	if err := client.activateDirectPeer(directKey, assignedIP); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	wgPeer := pair[0].dev.LookupPeer(directKey)
	wgPeer.lastHandshakeNano.Store(now.Add(-2 * time.Hour).UnixNano())
	client.mu.Lock()
	client.myID = 9
	client.peers[5] = &DiscoveredPeer{
		ID: 5, PublicKey: directKey, AssignedIP: assignedIP, P2PCapable: true,
		State: P2PStateEstablished, EstablishedAt: now.Add(-2 * time.Hour), RelayPeer: relayPeer,
	}
	client.noteDirectPeerLocked(directKey, now.Add(-2*time.Hour))
	client.rebuildIndexesLocked()
	client.mu.Unlock()

	// One maintenance tick, two hours after the previous one.
	client.maintainEpoch(now.Add(-2*time.Hour), now)
	client.maintainPeers(now)
	client.prewarm(now)

	client.mu.RLock()
	state := client.peers[5].State
	client.mu.RUnlock()
	if state != P2PStateDiscovered {
		t.Fatalf("stale direct peer is %v, want discovered", state)
	}
	if pair[0].dev.LookupPeer(directKey) != nil || client.HasDirectPathToIP(pair[1].ip) {
		t.Fatal("the stale direct path was not torn down")
	}
	if got := drainAttempts(client); !got[5] {
		t.Fatalf("the wake pre-warm punched %v, want the stale direct peer 5", got)
	}
	d := client.Diagnostics()
	if d.StaleDirect != 1 || len(d.Peers) != 1 || d.Peers[0].LastPunch != "direct path went quiet" {
		t.Fatalf("diagnostics %+v", d)
	}
}

// A direct path that goes quiet outside a wake is punched again by the
// sweep once its backoff passed, not only when traffic or the next epoch
// asks.
func TestStaleDirectPathIsSweptAfterBackoff(t *testing.T) {
	client := newPhase1Client(t)
	allowSweep(client)
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.handlePeerList(&P2PMessage{Payload: peerListOf(21)})
	drainAttempts(client)
	now := time.Now()
	client.mu.Lock()
	peer := client.peers[21]
	peer.State = P2PStateEstablished
	peer.EstablishedAt = now.Add(-10 * time.Minute)
	delete(client.sweep, 21)
	client.prewarmDue = false
	client.rebuildIndexesLocked()
	client.mu.Unlock()

	// No WireGuard peer: the handshake is "never", the path is dead.
	client.maintainPeers(now)
	client.prewarm(now)
	if got := drainAttempts(client); len(got) != 0 {
		t.Fatalf("punched %v at once outside an epoch start", got)
	}
	client.sweepTick(now.Add(time.Second))
	if got := drainAttempts(client); len(got) != 0 {
		t.Fatalf("punched %v inside the backoff", got)
	}
	client.sweepTick(now.Add(p2pRetryDelay(1) + time.Second))
	if got := drainAttempts(client); !got[21] {
		t.Fatalf("the sweep punched %v, want 21 after its backoff", got)
	}
}

// A network move that returns a direct path to the relay right after a
// punch request (inside the coordinator's window) still gets its new punch:
// the sweep asks once the window has passed. Before, tryP2PByID refused it
// and nothing asked again until traffic did.
func TestRepunchInsideCoordinatorWindowIsRetried(t *testing.T) {
	client := newPhase1Client(t)
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.handlePeerList(&P2PMessage{Payload: peerListOf(31)})
	drainAttempts(client)
	now := time.Now()
	client.mu.Lock()
	peer := client.peers[31]
	peer.State = P2PStateEstablished
	peer.punchRequestedAt = now.Add(-time.Second)
	delete(client.sweep, 31)
	client.mu.Unlock()

	_, repunch := client.resetForNetworkChange(true, now)
	if len(repunch) != 1 {
		t.Fatalf("repunch %v", repunch)
	}
	if client.tryP2PByID(31) {
		t.Fatal("a punch inside the coordinator window was not refused")
	}
	client.sweepTick(now.Add(time.Second))
	if got := drainAttempts(client); len(got) != 0 {
		t.Fatalf("swept %v inside the window", got)
	}
	client.sweepTick(now.Add(p2pCoordinatorWindow + time.Second))
	if got := drainAttempts(client); !got[31] {
		t.Fatalf("swept %v, want 31 after the window", got)
	}
}

// Budget: pinned, denied, not capable and active peers never enter a punch;
// a failed pair inside its 30-minute hold waits; an epoch started only by
// age queues no failed pair again.
func TestSweepBudget(t *testing.T) {
	client := newPhase1Client(t)
	allowSweep(client)
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.handlePeerList(&P2PMessage{Payload: peerListOf(41, 42, 43)})
	drainAttempts(client)
	now := time.Now()
	client.mu.Lock()
	client.relayPinned = map[string]struct{}{string(net.IPv4(10, 6, 0, 41).To4()): {}}
	held := client.peers[42]
	held.State = P2PStateFailed
	held.LastUsed = now
	client.rememberFailureLocked(held, held.ObservedAddr, now)
	client.peers[43].P2PCapable = false
	client.mu.Unlock()

	client.sweepTick(now.Add(time.Minute))
	if got := drainAttempts(client); len(got) != 0 {
		t.Fatalf("swept %v: a pinned, a held and an incapable peer", got)
	}
	client.mu.Lock()
	_, pinnedQueued := client.sweep[41]
	_, heldQueued := client.sweep[42]
	_, incapableQueued := client.sweep[43]
	client.mu.Unlock()
	if pinnedQueued || incapableQueued || !heldQueued {
		t.Fatalf("queue: pinned %v incapable %v held %v", pinnedQueued, incapableQueued, heldQueued)
	}
	client.sweepTick(now.Add(p2pPairRetryHold + time.Second))
	if got := drainAttempts(client); !got[42] {
		t.Fatalf("swept %v, want 42 once its hold passed", got)
	}

	client.mu.Lock()
	held.State = P2PStateFailed
	client.sweep = nil
	client.startEpochLocked(now, p2pEpochAgeReason)
	_, ageQueued := client.sweep[42]
	client.startEpochLocked(now, "coordinator observed a new address")
	_, moveQueued := client.sweep[42]
	client.mu.Unlock()
	if ageQueued || !moveQueued {
		t.Fatalf("failed pair queued by an age epoch %v, by a move %v", ageQueued, moveQueued)
	}

	// At most p2pSweepMaxPerEpoch peers per epoch.
	big := newPhase1Client(t)
	allowSweep(big)
	big.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	ids := make([]uint32, 0, 100)
	for i := range 100 {
		ids = append(ids, uint32(100+i))
	}
	big.handlePeerList(&P2PMessage{Payload: peerListOf(ids...)})
	big.mu.Lock()
	big.sweep = nil
	big.startEpochLocked(now, "woke from sleep")
	n := len(big.sweep)
	big.mu.Unlock()
	if n != p2pSweepMaxPerEpoch {
		t.Fatalf("epoch queued %d peers, want %d", n, p2pSweepMaxPerEpoch)
	}
}

// A new temporary IPv6 address in the same /64 (macOS rotates them, and an
// NWPathMonitor update often comes with one) is not a move: direct paths
// stay up. A new /64, a new IPv4 address or a new port is.
func TestCandidateNetworksIgnoreIPv6Rotation(t *testing.T) {
	v4 := net.UDPAddr{IP: net.IPv4(192, 168, 1, 20).To4(), Port: 51820}
	tempA := net.UDPAddr{IP: net.ParseIP("2001:db8:1:2:aaaa::1"), Port: 51820}
	tempB := net.UDPAddr{IP: net.ParseIP("2001:db8:1:2:bbbb::2"), Port: 51820}
	other := net.UDPAddr{IP: net.ParseIP("2001:db8:9:9::2"), Port: 51820}
	if !sameCandidateNetworks([]net.UDPAddr{v4, tempA}, []net.UDPAddr{tempB, v4}) {
		t.Fatal("a rotated temporary address counted as a move")
	}
	if !sameCandidateNetworks([]net.UDPAddr{v4, tempA}, []net.UDPAddr{v4, tempA, tempB}) {
		t.Fatal("a second address in the same /64 counted as a move")
	}
	for _, moved := range [][]net.UDPAddr{
		{v4, other},
		{{IP: net.IPv4(10, 0, 0, 42).To4(), Port: 51820}, tempA},
		{{IP: v4.IP, Port: 51821}, tempA},
		{v4},
	} {
		if sameCandidateNetworks([]net.UDPAddr{v4, tempA}, moved) {
			t.Fatalf("%v compared equal to the old networks", moved)
		}
	}
}

// The tunnel's own addresses are never candidates, whatever the interface
// is called: they are the configured interface addresses.
func TestOverlayAddressesAreNotCandidates(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	overlay := pair[0].ip
	pair[0].dev.SetOwnAddresses([]netip.Prefix{netip.PrefixFrom(overlay, 32)})
	ifaces := []p2pLocalInterface{{
		name: "en0", flags: net.FlagUp,
		ips: []net.IP{net.IP(overlay.AsSlice()), net.IPv4(192, 168, 1, 20).To4()},
	}}
	dropOverlayAddrs(ifaces, client.overlayAddr)
	got := filterLocalCandidates(nil, nil, ifaces, "", 51820)
	if len(got) != 1 || !got[0].IP.Equal(net.IPv4(192, 168, 1, 20)) {
		t.Fatalf("candidates %v, want only the LAN address", got)
	}
}

// The diagnostics carry each peer's state, path and last punch, the epoch
// and the network-change counters, and no private key.
func TestDiagnosticsSnapshot(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	client.localCandidates = func(port int) []net.UDPAddr {
		return []net.UDPAddr{{IP: net.IPv4(192, 168, 1, 20).To4(), Port: port}}
	}
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.handlePeerList(&P2PMessage{Payload: peerListOf(51, 52)})
	client.mu.Lock()
	client.peers[52].State = P2PStateFailed
	client.notePunchResultLocked(52, "punch timed out", time.Now())
	client.mu.Unlock()
	client.NetworkChanged()
	client.NetworkChanged()

	d := client.Diagnostics()
	if d.MyID != 7 || d.Epoch == 0 || d.NetChanges != 2 || d.NetMoves != 0 || len(d.Peers) != 2 || d.Relay != 2 {
		t.Fatalf("diagnostics %+v", d)
	}
	if d.Peers[0].ID != 51 || d.Peers[0].Path != "relay" || d.Peers[0].AssignedIP != "10.6.0.51" ||
		d.Peers[1].LastPunch != "punch timed out" || d.Peers[1].NATType != "port-restricted" {
		t.Fatalf("peers %+v", d.Peers)
	}
	b, err := json.Marshal(d)
	if err != nil {
		t.Fatal(err)
	}
	priv := pair[0].dev.staticIdentity.privateKey
	if strings.Contains(string(b), "private") || strings.Contains(string(b), hex.EncodeToString(priv[:])) {
		t.Fatal("the diagnostics carry a private key")
	}
	found := false
	for _, e := range d.Events {
		if strings.Contains(e.Text, "Network epoch") {
			found = true
		}
	}
	if !found {
		t.Fatalf("no epoch event in %v", d.Events)
	}
}
