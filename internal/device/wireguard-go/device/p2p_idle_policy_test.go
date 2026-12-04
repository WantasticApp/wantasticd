package device

import (
	"fmt"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
)

// tcpFallbackBind is a bind whose hub link is (or is not) on the TCP/TLS
// fallback.
type tcpFallbackBind struct {
	conn.Bind
	tcp atomic.Bool
}

func (b *tcpFallbackBind) SetP2PSTUNHandler(func([]byte, conn.Endpoint) bool) {}
func (b *tcpFallbackBind) UsingTCPFallback() bool                             { return b.tcp.Load() }

func hubCapsMsg(caps uint32, pollS uint16) *P2PMessage {
	return &P2PMessage{Subtype: P2PSubtypeHubCaps, Payload: encodeHubCaps(hubCaps{
		Caps: caps, Observers: []netip.AddrPort{netip.MustParseAddrPort("198.51.100.1:3478")}, PollIntervalS: pollS,
	})}
}

// A daemon punches no idle peer: new peers and epochs queue nothing, even
// when the hub allows the sweep. Embedded mode sweeps only while the hub's
// last HubCaps carries p2pCapIdleSweep, and turning it off empties the
// queue.
func TestIdleSweepOnlyEmbeddedAndHubAllowed(t *testing.T) {
	client := newPhase1Client(t)
	client.phase2.toServer = func(*P2PMessage) {}
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.handleHubCaps(hubCapsMsg(p2pCapDecline|p2pCapOutcome|p2pCapIdleSweep, 0))
	client.handlePeerList(&P2PMessage{Payload: peerListOf(1, 2, 3)})
	client.mu.Lock()
	client.startEpochLocked(time.Now(), "woke from sleep")
	queued := len(client.sweep)
	client.mu.Unlock()
	client.sweepTick(time.Now())
	if got := drainAttempts(client); queued != 0 || len(got) != 0 {
		t.Fatalf("daemon swept: queue %d, punched %v", queued, got)
	}

	// Embedded, but the hub never allowed it.
	app := newPhase1Client(t)
	app.phase2.toServer = func(*P2PMessage) {}
	app.sweepLocal.Store(true)
	app.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	app.handleHubCaps(hubCapsMsg(p2pCapDecline|p2pCapOutcome, 0))
	app.handlePeerList(&P2PMessage{Payload: peerListOf(1, 2)})
	if app.sweepActive() || len(app.sweep) != 0 {
		t.Fatalf("swept without the hub's bit: queue %d", len(app.sweep))
	}
	// The hub turns it on: new peers are swept.
	app.handleHubCaps(hubCapsMsg(p2pCapDecline|p2pCapOutcome|p2pCapIdleSweep, 0))
	app.handlePeerList(&P2PMessage{Payload: peerListOf(4, 5)})
	app.mu.RLock()
	_, q4 := app.sweep[4]
	app.mu.RUnlock()
	if !app.sweepActive() || !q4 {
		t.Fatalf("hub allowed the sweep, new peer queued %v", q4)
	}
	// And off again: the queue is dropped and nothing more is queued.
	app.handleHubCaps(hubCapsMsg(p2pCapDecline|p2pCapOutcome, 0))
	app.handlePeerList(&P2PMessage{Payload: peerListOf(6)})
	app.sweepTick(time.Now())
	if got := drainAttempts(app); app.sweepActive() || len(app.sweep) != 0 || len(got) != 0 {
		t.Fatalf("hub turned the sweep off: queue %d, punched %v", len(app.sweep), got)
	}

	// The device flag reaches a new client.
	dev := &Device{log: NewLogger(LogLevelSilent, "")}
	dev.SetP2PIdleSweep(true)
	c := NewP2PClient(dev)
	defer c.Close()
	if !c.sweepLocal.Load() {
		t.Fatal("SetP2PIdleSweep did not reach the client")
	}
}

// The peer-list poll follows HubCaps' interval, never faster than 15 s.
func TestPeerListIntervalFollowsHubCaps(t *testing.T) {
	client := newPhase1Client(t)
	client.phase2.toServer = func(*P2PMessage) {}
	if got := client.peerListInterval(); got != p2pPeerListInterval {
		t.Fatalf("without caps: %v", got)
	}
	client.handleHubCaps(hubCapsMsg(p2pCapDecline, 60))
	if got := client.peerListInterval(); got != time.Minute {
		t.Fatalf("hub asks 60 s: %v", got)
	}
	now := time.Now()
	client.lastPeerList.Store(now.Add(-30 * time.Second).UnixNano())
	if client.peerListDue(now) {
		t.Fatal("polled after 30 s with a 60 s hub interval")
	}
	client.handleHubCaps(hubCapsMsg(p2pCapDecline, 5))
	if got := client.peerListInterval(); got != p2pPeerListInterval {
		t.Fatalf("hub asks 5 s: %v, want the 15 s floor", got)
	}
	client.handleHubCaps(hubCapsMsg(p2pCapDecline, 0))
	if got := client.peerListInterval(); got != p2pPeerListInterval {
		t.Fatalf("hub sends 0: %v", got)
	}
}

// The selected exit node is not held for 30 minutes after a failed punch:
// its retry is capped at p2pRetryMaxDelay, also for a hold set before it
// was selected.
func TestExitNodeExemptFromPairHold(t *testing.T) {
	client := newPhase1Client(t)
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.handlePeerList(&P2PMessage{Payload: peerListOf(44, 45)})
	now := time.Now()
	client.mu.Lock()
	for _, id := range []uint32{44, 45} {
		peer := client.peers[id]
		peer.State = P2PStateFailed
		peer.LastUsed = now
		peer.PunchAttempts = 1
		client.rememberFailureLocked(peer, peer.ObservedAddr, now)
		client.setRetryGateLocked(peer)
	}
	held := client.retryAtLocked(client.peers[45])
	client.mu.Unlock()
	if want := now.Add(p2pPairRetryHold); !held.Equal(want) {
		t.Fatalf("ordinary peer retry at %v, want the pair hold %v", held, want)
	}

	client.SetPrewarmPeers([]NoisePublicKey{client.peers[44].PublicKey})
	client.mu.Lock()
	exitAt := client.retryAtLocked(client.peers[44])
	gate := client.attemptGates[44].Load()
	client.mu.Unlock()
	if exitAt.After(now.Add(p2pRetryMaxDelay)) || gate != exitAt.UnixNano() {
		t.Fatalf("exit node retry at %v (gate %v), want within %s", exitAt, time.Unix(0, gate), p2pRetryMaxDelay)
	}
}

// Neither the sweep nor the pre-warm punches while the hub link is on the
// TCP/TLS fallback; the pre-warm runs once it is back on UDP.
func TestNoIdlePunchesOnTCPFallback(t *testing.T) {
	client := newPhase1Client(t)
	bind := &tcpFallbackBind{}
	bind.tcp.Store(true)
	client.device.net.bind = bind
	allowSweep(client)
	exitKey := testPublicKey(9)
	client.SetPrewarmPeers([]NoisePublicKey{exitKey})
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.handlePeerList(&P2PMessage{Payload: peerListOf(1, 2, 9)})

	now := time.Now()
	client.prewarm(now)
	client.sweepTick(now.Add(time.Minute))
	if got := drainAttempts(client); len(got) != 0 || !client.prewarmDue {
		t.Fatalf("on TCP: punched %v, pre-warm still due %v", got, client.prewarmDue)
	}

	bind.tcp.Store(false)
	client.prewarm(now)
	if got := drainAttempts(client); !got[9] {
		t.Fatalf("back on UDP: pre-warm punched %v, want the exit node 9", got)
	}
	client.sweepTick(now.Add(time.Minute)) // after the new peers' first backoff
	if got := drainAttempts(client); len(got) == 0 {
		t.Fatal("back on UDP: the sweep punched nothing")
	}
}

// Epoch starts are at least p2pEpochMinGap apart: one asked for sooner
// waits, keeps the spent budget and starts from the maintenance tick.
func TestEpochStartsAreSpaced(t *testing.T) {
	client := newPhase1Client(t)
	client.handleRegisterAck(registerAck(7, testUDP("41.251.93.146:40000")))
	client.mu.Lock()
	client.idleSpent = 10
	start := client.epochAt
	client.mu.Unlock()

	for port := 40001; port < 40005; port++ { // a flapping CGNAT mapping
		client.handleRegisterAck(registerAck(7, testUDP(fmt.Sprintf("41.251.93.146:%d", port))))
	}
	client.mu.RLock()
	epoch, spent, deferred := client.epoch, client.idleSpent, client.epochDeferred
	client.mu.RUnlock()
	if epoch != 1 || spent != 10 || deferred == "" {
		t.Fatalf("flapping address: epoch %d, spent %d, deferred %q", epoch, spent, deferred)
	}
	client.maintainEpoch(start.Add(time.Minute-p2pMaintenanceInterval), start.Add(time.Minute))
	if client.Epoch() != 1 {
		t.Fatal("deferred epoch started inside the gap")
	}
	client.maintainEpoch(start.Add(p2pEpochMinGap-p2pMaintenanceInterval), start.Add(p2pEpochMinGap))
	client.mu.RLock()
	epoch, spent, deferred = client.epoch, client.idleSpent, client.epochDeferred
	client.mu.RUnlock()
	if epoch != 2 || spent != 0 || deferred != "" {
		t.Fatalf("after the gap: epoch %d, spent %d, deferred %q", epoch, spent, deferred)
	}
}

func persistentKeepalive(t *testing.T, dev *Device, key NoisePublicKey) string {
	t.Helper()
	s, err := dev.IpcGet()
	if err != nil {
		t.Fatal(err)
	}
	cur := false
	for _, line := range strings.Split(s, "\n") {
		k, v, _ := strings.Cut(line, "=")
		if k == "public_key" {
			cur = v == fmt.Sprintf("%x", key[:])
		}
		if cur && k == "persistent_keepalive_interval" {
			return v
		}
	}
	return ""
}

// A direct path without data for p2pDirectIdleTrim goes quiet (keepalives
// off), comes back with data, and once no handshake ran for
// p2pDirectStaleAfter is closed: back on the relay, no failed attempt, not
// swept and no longer pre-warmed. The selected exit node is never trimmed.
func TestIdleDirectPathIsTrimmed(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[0].dev)
	defer client.Close()
	destination := pair[1].ip.AsSlice()
	relayPeer := pair[0].dev.allowedips.Lookup(destination)
	client.serverPeerKey = relayPeer.handshake.remoteStatic

	directKey := testNoisePublicKey(0x77)
	assignedIP := net.IP(destination)
	if err := client.prepareDirectPeer(directKey, assignedIP, "127.0.0.1:55559"); err != nil {
		t.Fatal(err)
	}
	if err := client.activateDirectPeer(directKey, assignedIP); err != nil {
		t.Fatal(err)
	}
	if err := client.startDirectKeepalive(directKey); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	wgPeer := pair[0].dev.LookupPeer(directKey)
	wgPeer.lastHandshakeNano.Store(now.Add(-time.Minute).UnixNano())
	wgPeer.lastDataNano.Store(now.Add(-p2pDirectIdleTrim - time.Minute).UnixNano())
	client.mu.Lock()
	client.myID = 9
	client.peers[5] = &DiscoveredPeer{
		ID: 5, PublicKey: directKey, AssignedIP: assignedIP, P2PCapable: true,
		State: P2PStateEstablished, EstablishedAt: now.Add(-time.Hour), RelayPeer: relayPeer,
	}
	client.attemptGates[5] = new(atomic.Int64)
	client.noteDirectPeerLocked(directKey, now)
	client.rebuildIndexesLocked()
	client.mu.Unlock()

	// The selected exit node stays in use.
	client.SetPrewarmPeers([]NoisePublicKey{directKey})
	client.maintainPeers(now)
	if !client.peers[5].quietAt.IsZero() || persistentKeepalive(t, pair[0].dev, directKey) != "25" {
		t.Fatal("the selected exit node went quiet")
	}
	client.SetPrewarmPeers(nil)

	client.maintainPeers(now)
	if client.peers[5].quietAt.IsZero() || persistentKeepalive(t, pair[0].dev, directKey) != "0" {
		t.Fatalf("idle path not quiet: keepalive %q", persistentKeepalive(t, pair[0].dev, directKey))
	}
	if client.peers[5].State != P2PStateEstablished || pair[0].dev.LookupPeer(directKey) == nil {
		t.Fatal("a quiet path with a fresh handshake was torn down")
	}

	// Data again: keepalives back on.
	later := now.Add(p2pMaintenanceInterval)
	wgPeer.lastDataNano.Store(later.UnixNano())
	client.maintainPeers(later)
	if !client.peers[5].quietAt.IsZero() || persistentKeepalive(t, pair[0].dev, directKey) != "25" {
		t.Fatal("data did not bring the path back")
	}

	// Idle again, then no handshake for p2pDirectStaleAfter: closed.
	idle := later.Add(p2pDirectIdleTrim)
	wgPeer.lastHandshakeNano.Store(idle.Add(-time.Minute).UnixNano())
	client.maintainPeers(idle)
	if client.peers[5].quietAt.IsZero() {
		t.Fatal("path not quiet the second time")
	}
	wgPeer.lastHandshakeNano.Store(idle.Add(-p2pDirectStaleAfter - time.Second).UnixNano())
	client.maintainPeers(idle.Add(p2pMaintenanceInterval))

	client.mu.RLock()
	peer := client.peers[5]
	state, attempts, trimmed, stale := peer.State, peer.PunchAttempts, client.idleTrimmed, client.staleDirect
	_, recent := client.recentPeers[directKey]
	_, swept := client.sweep[5]
	client.mu.RUnlock()
	if state != P2PStateDiscovered || pair[0].dev.LookupPeer(directKey) != nil || client.HasDirectPathToIP(pair[1].ip) {
		t.Fatalf("idle path not closed: state %v", state)
	}
	if attempts != 0 || trimmed != 1 || stale != 0 || recent || swept {
		t.Fatalf("closed idle path: attempts %d, trimmed %d, stale %d, recent %v, swept %v", attempts, trimmed, stale, recent, swept)
	}
	if got := pair[0].dev.allowedips.Lookup(destination); got != relayPeer {
		t.Fatalf("the peer's address routes to %v, not the relay", got)
	}
}
