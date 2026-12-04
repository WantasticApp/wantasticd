package device

import (
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
)

// Two real devices on loopback punch to each other. The coordinator is
// simulated by handing each side the PunchRelay it would send.

type e2eNode struct {
	dev    *Device
	pub    NoisePublicKey
	client *P2PClient
	ip     net.IP
}

// lossyBind drops outgoing packets for which drop returns true.
type lossyBind struct {
	conn.Bind
	drop func(packet []byte, ep conn.Endpoint) bool
}

func (b *lossyBind) Send(bufs [][]byte, ep conn.Endpoint) error {
	kept := bufs[:0:0]
	for _, buf := range bufs {
		if b.drop == nil || !b.drop(buf, ep) {
			kept = append(kept, buf)
		}
	}
	if len(kept) == 0 {
		return nil
	}
	return b.Bind.Send(kept, ep)
}

func isOuterPunchPacket(packet []byte) bool {
	return len(packet) == 45 && binary.LittleEndian.Uint32(packet[:4]) == MessageP2PType &&
		packet[4] == P2PSubtypePunchPacket
}

func newE2ENode(t *testing.T, name string, coordinator NoisePublicKey, ip net.IP, bind conn.Bind) *e2eNode {
	t.Helper()
	var priv NoisePrivateKey
	if _, err := rand.Read(priv[:]); err != nil {
		t.Fatal(err)
	}
	n := &e2eNode{ip: ip.To4(), pub: priv.publicKey()}
	level := LogLevelError
	if testing.Verbose() {
		level = LogLevelVerbose
	}
	if bind == nil {
		bind = conn.NewDefaultBind()
	}
	n.dev = NewDevice(tuntest.NewChannelTUN().TUN(), bind, NewLogger(level, name+": "))
	cfg := fmt.Sprintf("private_key=%s\nlisten_port=0\nreplace_peers=true\npublic_key=%s\nendpoint=127.0.0.1:9\nallowed_ip=10.255.255.0/24\n",
		hex.EncodeToString(priv[:]), hex.EncodeToString(coordinator[:]))
	if err := n.dev.IpcSet(cfg); err != nil {
		t.Fatal(err)
	}
	if err := n.dev.Up(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(n.dev.Close)
	n.dev.StartP2P(coordinator)
	n.client = n.dev.GetP2PClient()
	return n
}

func (n *e2eNode) addr() net.UDPAddr {
	return net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(n.dev.net.port)}
}

// relayFor is the PunchRelay the coordinator sends about peer.
func relayFor(peer *e2eNode, peerID uint32, nonce [8]byte) *P2PMessage {
	addr := peer.addr()
	m := &P2PMessage{Subtype: P2PSubtypePunchRelay, TargetID: peerID, Nonce: nonce}
	copy(m.PublicKey[:], peer.pub[:])
	m.SetObservedAddr(&addr)
	m.Payload = AppendP2PCandidatePayload(peer.ip, []net.UDPAddr{addr})
	return m
}

// unreachableRelayFor is relayFor with only an address that drops packets,
// as when the peer's NAT mapping was observed wrongly.
func unreachableRelayFor(peer *e2eNode, peerID uint32, nonce [8]byte) *P2PMessage {
	m := relayFor(peer, peerID, nonce)
	bad := net.UDPAddr{IP: net.IPv4(127, 0, 0, 2), Port: 9}
	m.SetObservedAddr(&bad)
	m.Payload = AppendP2PCandidatePayload(peer.ip, []net.UDPAddr{bad})
	return m
}

func randomNonce(t *testing.T) (nonce [8]byte) {
	if _, err := rand.Read(nonce[:]); err != nil {
		t.Fatal(err)
	}
	return nonce
}

func newE2EPair(t *testing.T, bindB conn.Bind) (a, b *e2eNode) {
	var coordinatorPriv NoisePrivateKey
	if _, err := rand.Read(coordinatorPriv[:]); err != nil {
		t.Fatal(err)
	}
	coordinator := coordinatorPriv.publicKey()
	a = newE2ENode(t, "A", coordinator, net.IPv4(10, 255, 255, 2), nil)
	b = newE2ENode(t, "B", coordinator, net.IPv4(10, 255, 255, 3), bindB)
	return a, b
}

const (
	e2eIDA = uint32(2001)
	e2eIDB = uint32(2002)
)

func waitDirect(t *testing.T, a, b *e2eNode, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if a.client.GetEndpoint(e2eIDB) != nil && b.client.GetEndpoint(e2eIDA) != nil {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	for name, n := range map[string]*e2eNode{"A": a, "B": b} {
		for _, p := range n.client.GetDiscoveredPeers() {
			t.Logf("%s: peer %d state=%v", name, p.ID, p.State)
		}
	}
	t.Fatalf("direct path not established within %s", timeout)
}

func runE2E(t *testing.T, delayB time.Duration) {
	a, b := newE2EPair(t, nil)
	nonce := randomNonce(t)
	a.client.HandleMessage(relayFor(b, e2eIDB, nonce))
	time.Sleep(delayB)
	b.client.HandleMessage(relayFor(a, e2eIDA, nonce))
	waitDirect(t, a, b, 15*time.Second)
}

func TestP2PE2ESimultaneous(t *testing.T) { runE2E(t, 0) }
func TestP2PE2EDelayed(t *testing.T)      { runE2E(t, 3*time.Second) }

// The coordinator advertises only the outer translated endpoint; private
// addresses behind multiple routers are also present but are unreachable
// across sites. The real WireGuard devices still need to finish an encrypted
// direct handshake using the observed endpoint.
func TestP2PE2ENestedNATRelayMetadata(t *testing.T) {
	a, b := newE2EPair(t, nil)
	nonce := randomNonce(t)
	metadata := func(peer *e2eNode, id uint32, innerIP string) *P2PMessage {
		m := relayFor(peer, id, nonce)
		local := net.UDPAddr{IP: net.ParseIP(innerIP), Port: int(peer.dev.net.port)}
		m.SetLocalAddr(&local)
		m.Payload = AppendP2PCandidatePayload(peer.ip, []net.UDPAddr{peer.addr(), local})
		return m
	}
	a.client.HandleMessage(metadata(b, e2eIDB, "10.0.0.2"))
	b.client.HandleMessage(metadata(a, e2eIDA, "192.168.1.20"))
	waitDirect(t, a, b, 15*time.Second)
}

// B only has a wrong address for A, so only A's punches arrive; B's answers
// are the only way A learns the path works.
func TestP2PE2EOneWay(t *testing.T) {
	a, b := newE2EPair(t, nil)
	nonce := randomNonce(t)
	a.client.HandleMessage(relayFor(b, e2eIDB, nonce))
	b.client.HandleMessage(unreachableRelayFor(a, e2eIDA, nonce))
	waitDirect(t, a, b, 15*time.Second)
}

// B is behind a port-rewriting NAT: the coordinator saw it at a port next to
// its real one, and B only has a wrong address for A. A has a stable public
// endpoint, so it sprays B's port neighbourhood; the spray reaching B's real
// port is the only way a direct path forms.
func TestP2PE2ESprayReachesPortRewritingPeer(t *testing.T) {
	isPublic := p2pIsPublicIPv4
	p2pIsPublicIPv4 = func(addr net.UDPAddr) bool { return addr.IP.Equal(net.IPv4(127, 0, 0, 1)) }
	t.Cleanup(func() { p2pIsPublicIPv4 = isPublic })

	a, b := newE2EPair(t, nil)
	a.client.mu.Lock()
	a.client.observedAddr = a.addr()
	a.client.localAddr = a.addr()
	a.client.mu.Unlock()

	nonce := randomNonce(t)
	relay := relayFor(b, e2eIDB, nonce)
	observed := b.addr()
	observed.Port -= 5
	local := net.UDPAddr{IP: net.IPv4(192, 0, 2, 1), Port: observed.Port + 5} // unroutable; carries the listen port
	relay.SetObservedAddr(&observed)
	relay.SetLocalAddr(&local)
	relay.Payload = AppendP2PCandidatePayload(b.ip, []net.UDPAddr{observed})
	a.client.HandleMessage(relay)
	b.client.HandleMessage(unreachableRelayFor(a, e2eIDA, nonce))
	waitDirect(t, a, b, 15*time.Second)
}

// As OneWay, and B's first answers to A are lost. B must keep answering
// later punches instead of answering only once.
func TestP2PE2EOneWayLostReply(t *testing.T) {
	var portA atomic.Int64
	var dropped atomic.Int32
	bindB := &lossyBind{Bind: conn.NewDefaultBind()}
	bindB.drop = func(packet []byte, ep conn.Endpoint) bool {
		if !isOuterPunchPacket(packet) || ep.DstToString() != fmt.Sprintf("127.0.0.1:%d", portA.Load()) {
			return false
		}
		return dropped.Add(1) <= 3
	}
	a, b := newE2EPair(t, bindB)
	portA.Store(int64(a.dev.net.port))

	nonce := randomNonce(t)
	a.client.HandleMessage(relayFor(b, e2eIDB, nonce))
	b.client.HandleMessage(unreachableRelayFor(a, e2eIDA, nonce))
	waitDirect(t, a, b, 15*time.Second)
	if got := dropped.Load(); got <= 3 {
		t.Fatalf("B answered A %d times, want more than the 3 dropped", got)
	}
}

// Both sides asked at once: the coordinator relays twice with different
// nonces and each side sees them in the opposite order.
func TestP2PE2ESimultaneousRelaysWithDifferentNonces(t *testing.T) {
	a, b := newE2EPair(t, nil)
	first, second := randomNonce(t), randomNonce(t)
	a.client.HandleMessage(relayFor(b, e2eIDB, first))
	b.client.HandleMessage(relayFor(a, e2eIDA, second))
	a.client.HandleMessage(relayFor(b, e2eIDB, second))
	b.client.HandleMessage(relayFor(a, e2eIDA, first))
	waitDirect(t, a, b, 15*time.Second)
}

// A relay for an established peer means the peer lost the direct path: both
// sides must punch again instead of the established side ignoring it.
func TestP2PE2EEstablishedPeerRejoinsNewRelay(t *testing.T) {
	a, b := newE2EPair(t, nil)
	nonce := randomNonce(t)
	a.client.HandleMessage(relayFor(b, e2eIDB, nonce))
	b.client.HandleMessage(relayFor(a, e2eIDA, nonce))
	waitDirect(t, a, b, 15*time.Second)
	bIP, bOK := ipv4Netip(b.ip)
	aIP, aOK := ipv4Netip(a.ip)
	if !aOK || !bOK || !a.client.HasDirectPathToIP(bIP) || !b.client.HasDirectPathToIP(aIP) {
		t.Fatal("established encrypted P2P paths were missing from the exit guard index")
	}

	// A relay racing the promotion is ignored.
	a.client.HandleMessage(relayFor(b, e2eIDB, randomNonce(t)))
	if a.client.GetEndpoint(e2eIDB) == nil {
		t.Fatal("relay within the grace period tore down a fresh direct path")
	}

	for _, side := range []struct {
		n  *e2eNode
		id uint32
	}{{a, e2eIDB}, {b, e2eIDA}} {
		side.n.client.mu.Lock()
		side.n.client.peers[side.id].EstablishedAt = time.Now().Add(-time.Minute)
		side.n.client.mu.Unlock()
	}
	before := time.Now()
	again := randomNonce(t)
	a.client.HandleMessage(relayFor(b, e2eIDB, again))
	if a.client.GetEndpoint(e2eIDB) != nil {
		t.Fatal("established peer ignored a new punch relay")
	}
	if a.client.HasDirectPathToIP(bIP) {
		t.Fatal("relay transition left the exit guard direct-path index enabled")
	}
	if a.dev.LookupPeer(b.pub) != nil && a.dev.allowedips.Lookup(b.ip) == a.dev.LookupPeer(b.pub) {
		t.Fatal("direct peer kept the VPN route after the new relay")
	}
	b.client.HandleMessage(relayFor(a, e2eIDA, again))
	waitDirect(t, a, b, 15*time.Second)
	if !a.client.HasDirectPathToIP(bIP) {
		t.Fatal("restored encrypted P2P path was missing from the exit guard index")
	}
	a.client.mu.RLock()
	establishedAt := a.client.peers[e2eIDB].EstablishedAt
	a.client.mu.RUnlock()
	if establishedAt.Before(before) {
		t.Fatalf("direct path was not re-established after the new relay")
	}
}

// TestP2PE2EQuietDirectPathFallsBackToTheRelay: a direct path that went
// quiet (the field's "direct, then lost") hands the peer's VPN address back
// to the coordinator peer at once, so pings and traffic injected for it take
// the relay instead of a removed peer, and the idle sweep queues the peer
// to be punched again without waiting for traffic.
func TestP2PE2EQuietDirectPathFallsBackToTheRelay(t *testing.T) {
	a, b := newE2EPair(t, nil)
	nonce := randomNonce(t)
	a.client.HandleMessage(relayFor(b, e2eIDB, nonce))
	b.client.HandleMessage(relayFor(a, e2eIDA, nonce))
	waitDirect(t, a, b, 15*time.Second)

	coordinator := a.dev.LookupPeer(a.client.serverPeerKey)
	direct := a.dev.LookupPeer(b.pub)
	if coordinator == nil || direct == nil || a.dev.allowedips.Lookup(b.ip) != direct {
		t.Fatal("the direct path does not carry the peer's VPN address")
	}

	// The last handshake is older than p2pDirectStaleAfter.
	direct.lastHandshakeNano.Store(time.Now().Add(-p2pDirectStaleAfter - time.Minute).UnixNano())
	a.client.maintainPeers(time.Now())

	if a.dev.LookupPeer(b.pub) != nil {
		t.Fatal("the quiet direct peer is still installed")
	}
	if got := a.dev.allowedips.Lookup(b.ip); got != coordinator {
		t.Fatalf("the peer's VPN address routes to %v, not the relay", got)
	}
	echo := make([]byte, 28)
	echo[0], echo[8], echo[9] = 0x45, 64, 1
	binary.BigEndian.PutUint16(echo[2:4], uint16(len(echo)))
	copy(echo[12:16], a.ip)
	copy(echo[16:20], b.ip)
	echo[20] = 8 // ICMP echo request
	if !a.dev.InjectOutbound(echo) {
		t.Fatal("an echo for the peer found no running peer after the teardown")
	}

	d := a.client.Diagnostics()
	var peer *P2PPeerDiagnostics
	for i := range d.Peers {
		if d.Peers[i].ID == e2eIDB {
			peer = &d.Peers[i]
		}
	}
	// A daemon does not sweep: traffic or the next pre-warm punches again.
	if peer == nil || peer.Path != "relay" || peer.State != "discovered" || peer.Sweep ||
		peer.LastPunch != "direct path went quiet" || d.StaleDirect != 1 {
		t.Fatalf("diagnostics after the teardown: %+v stale=%d", peer, d.StaleDirect)
	}
}
