package device

import (
	"bytes"
	"context"
	"crypto/subtle"
	"encoding/binary"
	"fmt"
	"math"
	"net"
	"net/netip"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/platform/sockprotect"

	"golang.org/x/crypto/blake2s"
)

const (
	p2pPunchTimeout        = 12 * time.Second
	p2pStalledAttemptTTL   = 30 * time.Second
	p2pRetryBaseDelay      = 5 * time.Second
	p2pRetryMaxDelay       = time.Minute
	p2pMaxPredictedTargets = 16
	p2pMaxPeerListEntries  = 4096
	p2pControlQueueSize    = 256
	p2pAttemptQueueSize    = 256
	p2pPunchQueueSize      = 128
	p2pPromotionQueueSize  = 128
	p2pPunchWorkers        = 4
	p2pPromotionWorkers    = 2
	p2pAttemptGateInterval = 2 * time.Second
	p2pHandshakeTimeout    = 20 * time.Second
	p2pHandshakePoll       = 50 * time.Millisecond
	p2pDirectStaleAfter    = 4 * time.Minute

	// p2pPeerForgetAfter drops discovery entries the coordinator stopped
	// listing; it lists peers seen within 5 minutes. Between full lists a
	// Phase 0 coordinator sends only the peers that changed, and a full list
	// goes out at the first poll (p2pPeerListInterval) after 5 minutes, so
	// an idle peer is listed only about every 5 minutes. Three of those
	// intervals (at least 2.5) keep one lost full list, a plain UDP control
	// datagram, from forgetting every idle peer.
	p2pPeerForgetAfter = 18 * time.Minute
	// p2pReregisterInterval re-announces candidates so a restarted
	// coordinator relearns them without waiting for an ID change.
	p2pReregisterInterval = 60 * time.Second
	// p2pPunchReplyInterval rate-limits answers to authenticated punches.
	p2pPunchReplyInterval = 100 * time.Millisecond
	// p2pResponderFallback is how long the side that waits for the peer's
	// handshake initiation waits before initiating itself.
	p2pResponderFallback = 3 * time.Second
	// p2pNonceGrace is the window in which a second relay for the same peer
	// (both sides asked at once) joins the running session instead of
	// restarting it.
	p2pNonceGrace = 2 * time.Second
	// p2pEstablishedRelayGrace ignores a relay that races the promotion it
	// belongs to; a later relay means the peer lost the direct path.
	p2pEstablishedRelayGrace = 5 * time.Second
	p2pMaxIPv4Candidates     = 16
	p2pMaxIPv6Candidates     = 2

	p2pMaintenanceInterval = 5 * time.Second
	// p2pPeerListInterval paces peer-list polls; every RegisterAck asks for
	// one more. Punch relays carry fresh endpoints, so the list is only for
	// discovery, names and peers that moved. With Phase 0 incremental lists
	// an unchanged poll gets no reply, so a newly online peer is found within
	// 15 s for the cost of one small request.
	p2pPeerListInterval = 15 * time.Second
	// p2pPairRetryHold: after a punch towards a peer failed, the pair is
	// tried again only in a new network epoch, when the peer's endpoint
	// changed, or after this long. Punches that work almost always work the
	// first time; repeating one against the same NATs only costs traffic.
	p2pPairRetryHold = 30 * time.Minute
	// p2pEpochMaxAge starts a new network epoch even without a change.
	p2pEpochMaxAge = 30 * time.Minute
	// p2pEpochMinGap spaces epoch starts: one asked for sooner (a TCP
	// reconnect, multi-WAN or a CGNAT mapping that keeps moving the
	// observed address) waits until this long after the last one, so a
	// flapping address cannot refill the idle-punch budget, void the pair
	// holds and send a NatReport on every change.
	p2pEpochMinGap = 2 * time.Minute
	// p2pDirectIdleTrim: a direct path that carried no data (keepalives
	// and handshakes do not count) for this long goes quiet: this side
	// stops its keepalives, and once neither side sends (no handshake for
	// p2pDirectStaleAfter) the path is torn down and the peer is back on
	// the relay until traffic asks for it again. Without it every peer
	// ever punched stayed a live WireGuard peer with keepalives and a
	// rekey every 2 minutes. Not for the selected exit node, nor while the
	// idle sweep runs (it keeps idle peers direct on purpose).
	p2pDirectIdleTrim = 10 * time.Minute
	// p2pSleepGap between maintenance ticks (wall clock) means the device
	// slept; its NAT mappings and maybe its network changed.
	p2pSleepGap = 60 * time.Second
	// p2pRegisterAckWait is how long a punch waits on an unanswered
	// Register before registering again.
	p2pRegisterAckWait = 2 * time.Second
	// p2pCoordinatorWindow is the coordinator's punch window
	// (coordinatorPunchNonceTTL on the hub): a second request from this side
	// inside it gets no relay, so no retry is asked for before it ends.
	p2pCoordinatorWindow = 18 * time.Second
	// p2pMaxRecentPeers peers that had a direct path within
	// p2pRecentPeerWindow are punched at the start of each epoch.
	p2pMaxRecentPeers   = 8
	p2pRecentPeerWindow = 24 * time.Hour
)

type P2PClient struct {
	device *Device

	// extraCandidates are reachable addresses found outside the interface
	// list (a router port mapping); reregister asks the maintenance loop to
	// announce a changed set.
	extraCandidates atomic.Pointer[[]net.UDPAddr]
	reregister      atomic.Bool
	lastRegister    atomic.Int64
	// registerSeq counts Registers sent; ackedSeq (guarded by mu) is its
	// value when the last RegisterAck arrived.
	registerSeq  atomic.Uint64
	lastPeerList atomic.Int64
	// localCandidates gathers the interface candidates; nil means
	// collectLocalCandidates (tests replace it).
	localCandidates func(port int) []net.UDPAddr
	// spraying admits one port spray at a time (see punchSpray).
	spraying atomic.Bool
	// sendBudget paces every punch and spray packet of this agent.
	sendBudget p2pSendBucket

	myID          uint32
	myPublicKey   NoisePublicKey
	serverPeerKey NoisePublicKey
	localAddr     net.UDPAddr
	observedAddr  net.UDPAddr
	// registered are the candidates last announced to the coordinator.
	registered []net.UDPAddr
	// registeredLocal is registered without the extra candidates;
	// netChangeCandidates is what it was at Start or at the last
	// NetworkChanged, which compares the two.
	registeredLocal     []net.UDPAddr
	netChangeCandidates []net.UDPAddr

	peers    map[uint32]*DiscoveredPeer
	mu       sync.RWMutex
	sessions map[uint32]*P2PSession

	peerKeyIndex   map[NoisePublicKey]uint32
	peerNames      map[NoisePublicKey]string
	attemptGates   map[uint32]*atomic.Int64
	sessionByNonce map[[8]byte]*P2PSession
	destinations   atomic.Pointer[p2pDestinationIndex]
	closed         atomic.Bool // permanent deny for packet-path direct checks
	// relayPinned (phase-3 residual #1) holds overlay IPs (raw address bytes) the
	// hub says must stay on the relay — permitted but scoped pairs that may not use
	// a direct tunnel. tryP2PByID refuses to promote a pinned peer. Guarded by mu.
	relayPinned map[string]struct{}

	// epoch counts network epochs: it moves when the coordinator observes a
	// new address, the announced candidates change, the device wakes from
	// sleep, or p2pEpochMaxAge passes. Guarded by mu, as is the rest of
	// this block.
	epoch    uint64
	epochAt  time.Time
	epochObs net.UDPAddr
	// pairMemory remembers failed punches per peer key (see retryAtLocked).
	pairMemory map[NoisePublicKey]p2pPairResult
	// pendingPunch holds punch requests waiting for a RegisterAck, so the
	// coordinator relays what this side's roles were computed from.
	pendingPunch map[uint32]struct{}
	// ackedSeq is registerSeq at the last RegisterAck; registerAt is when
	// the last Register was sent (monotonic).
	ackedSeq   uint64
	registerAt time.Time
	// routeIP and routeIP6 are the default-route source addresses at the
	// last maintenance tick (once routeSeen); a change re-registers at once.
	routeIP, routeIP6 net.IP
	routeSeen         bool
	// prewarmDue asks for the epoch-start punches to the exit node
	// (prewarmKeys) and to peers with a recent direct path (recentPeers).
	prewarmDue  bool
	prewarmKeys []NoisePublicKey
	recentPeers map[NoisePublicKey]time.Time

	ctx       context.Context
	cancel    context.CancelFunc
	startOnce sync.Once
	closeOnce sync.Once
	workers   sync.WaitGroup

	controlQueue   chan p2pControlEvent
	attemptQueue   chan uint32
	punchQueue     chan p2pPunchJob
	promotionQueue chan p2pPromotionJob

	droppedControl  atomic.Uint64
	droppedAttempts atomic.Uint64

	// phase2 is NAT classification and outcome reporting (p2p_phase2.go).
	phase2 p2pPhase2

	// sweep holds the peers the idle sweep will punch (p2p_sweep.go);
	// sweepSent counts the attempts it queued. epochReason is why the
	// current epoch started. netChanges and netMoves count NetworkChanged
	// calls and those that found the candidates moved, staleDirect the
	// direct paths torn down because they went quiet. All guarded by mu.
	sweep         map[uint32]struct{}
	sweepSent     uint64
	epochReason   string
	netChanges    uint64
	netMoves      uint64
	lastNetChange time.Time
	staleDirect   uint64
	// events is the diagnostics' ring of control-plane events.
	events p2pEventLog

	// idleSpent is how much of this epoch's budget for punches no traffic
	// asked for is spent (p2p_sweep.go). Guarded by mu.
	idleSpent int
	// epochDeferred is the reason of an epoch start that came within
	// p2pEpochMinGap of the last one; the maintenance tick starts it once
	// the gap passed. idleTrimmed counts direct paths closed for being
	// idle. Guarded by mu.
	epochDeferred string
	idleTrimmed   uint64

	// sweepLocal is set where the idle sweep may run (embedded mode, the
	// app extension; SetP2PIdleSweep), hubSweep while the hub's last
	// HubCaps allows it (p2pCapIdleSweep). The sweep runs only with both.
	sweepLocal atomic.Bool
	hubSweep   atomic.Bool
	// peerListEvery is the hub's poll interval from HubCaps, in
	// nanoseconds (0: none; p2pPeerListInterval).
	peerListEvery atomic.Int64
}

type DiscoveredPeer struct {
	ID             uint32
	PublicKey      NoisePublicKey
	LocalAddr      net.UDPAddr
	ObservedAddr   net.UDPAddr
	CandidateAddrs []net.UDPAddr
	NATType        NATType
	P2PCapable     bool

	State         P2PState
	DirectConn    *net.UDPConn
	Endpoint      conn.Endpoint
	RelayPeer     *Peer
	LastUsed      time.Time
	LastSeen      time.Time
	EstablishedAt time.Time
	AssignedIP    net.IP
	PunchAttempts int
	// punchRequestedAt is when this side last asked the coordinator for a
	// punch towards the peer (see p2pCoordinatorWindow).
	punchRequestedAt time.Time
	// declines counts the coordinator's empty answers (target offline or not
	// permitted) since the last relay with the peer's endpoints. They back
	// off like failed attempts but use up no attempt.
	declines int
	// declineUntil is the hold a PunchDecline asked for (Phase 2 hubs).
	declineUntil time.Time

	// lastTxBytes/lastTxAt track when this side last sent on a direct
	// path, for p2pDirectKeepalive.
	lastTxBytes uint64
	lastTxAt    time.Time
	// quietAt is when this side stopped its keepalives on an idle direct
	// path (p2pDirectIdleTrim); zero while the path is in use.
	quietAt time.Time

	// lastPunchResult and lastPunchAt are the last attempt's result for
	// the diagnostics ("direct", "timeout", "unavailable", ...).
	lastPunchResult string
	lastPunchAt     time.Time
}

type P2PState int

const (
	P2PStateDiscovered P2PState = iota
	P2PStateTrying
	P2PStateEstablished
	P2PStateFailed
)

type NATType int

const (
	NATUnknown NATType = iota
	NATNone
	NATFullCone
	NATRestricted
	NATPortRestricted
	NATSymmetric
)

type P2PSession struct {
	TargetID       uint32
	TargetPubKey   NoisePublicKey
	LocalAddr      net.UDPAddr
	ObservedAddr   net.UDPAddr
	CandidateAddrs []net.UDPAddr
	AssignedIP     net.IP
	Nonce          [8]byte
	Established    bool
	Promoting      bool
	done           chan struct{}
	doneOnce       sync.Once

	// altNonce is the nonce of a second relay for the same pair that arrived
	// within p2pNonceGrace; punches carrying it are accepted too.
	altNonce    [8]byte
	hasAltNonce bool
	createdAt   time.Time
	promotedAt  time.Time
	lastReply   time.Time
	// punchesSent counts this attempt's punch packets, and peerFacing is
	// where the peer's first authenticated punch came from (Rung 3c), for
	// PunchOutcome. peerFacing is guarded by the client's mu.
	punchesSent atomic.Uint32
	peerFacing  net.UDPAddr
}

func (s *P2PSession) acceptsNonce(nonce [8]byte) bool {
	return nonce == s.Nonce || (s.hasAltNonce && nonce == s.altNonce)
}

type p2pDestinationIndex struct {
	byIP       map[netip.Addr]p2pDestination
	directByIP map[netip.Addr]struct{}
}

type p2pDestination struct {
	peerID uint32
	gate   *atomic.Int64
}

type p2pControlEvent struct {
	message *P2PMessage
	punch   [41]byte
	addr    net.UDPAddr
}

type p2pPunchJob struct {
	peerID       uint32
	session      *P2PSession
	packet       []byte
	targets      []conn.Endpoint
	primaryCount int // observed and host candidates; predicted ports follow
	// held targets (the peer's public IPv4 addresses) wait reflexiveDelay.
	held           []bool
	reflexiveDelay time.Duration
	// spray is swept sweeps times, paced, after the plain punch had a head
	// start (see punchSpray).
	spray  []conn.Endpoint
	sweeps int
}

// p2pPairResult is a failed punch towards a peer: in which epoch, at which of
// its endpoints, and when.
type p2pPairResult struct {
	epoch        uint64
	peerObserved string
	failedAt     time.Time
}

type p2pPromotionJob struct {
	peerID     uint32
	session    *P2PSession
	publicKey  NoisePublicKey
	assignedIP net.IP
	endpoint   conn.Endpoint
	relayPeer  *Peer
	startedAt  time.Time
}

func normalizeUDPAddr(addr net.UDPAddr) net.UDPAddr {
	if ip4 := addr.IP.To4(); ip4 != nil {
		addr.IP = append(net.IP(nil), ip4...)
		return addr
	}
	if ip16 := addr.IP.To16(); ip16 != nil {
		addr.IP = append(net.IP(nil), ip16...)
	}
	return addr
}

func isUsablePunchAddr(addr net.UDPAddr) bool {
	if addr.Port <= 0 || addr.IP == nil {
		return false
	}
	ip := addr.IP
	if ip4 := ip.To4(); ip4 != nil {
		ip = ip4
	}
	return !ip.IsUnspecified()
}

func NewP2PClient(device *Device, serverKeys ...NoisePublicKey) *P2PClient {
	ctx, cancel := context.WithCancel(context.Background())
	client := &P2PClient{
		device:         device,
		peers:          make(map[uint32]*DiscoveredPeer),
		sessions:       make(map[uint32]*P2PSession),
		peerKeyIndex:   make(map[NoisePublicKey]uint32),
		attemptGates:   make(map[uint32]*atomic.Int64),
		sessionByNonce: make(map[[8]byte]*P2PSession),
		ctx:            ctx,
		cancel:         cancel,
		controlQueue:   make(chan p2pControlEvent, p2pControlQueueSize),
		attemptQueue:   make(chan uint32, p2pAttemptQueueSize),
		punchQueue:     make(chan p2pPunchJob, p2pPunchQueueSize),
		promotionQueue: make(chan p2pPromotionJob, p2pPromotionQueueSize),
		myPublicKey:    device.staticIdentity.publicKey,
	}
	if len(serverKeys) > 0 {
		client.serverPeerKey = serverKeys[0]
	}
	client.sweepLocal.Store(device.p2pIdleSweep.Load())
	client.destinations.Store(&p2pDestinationIndex{byIP: make(map[netip.Addr]p2pDestination)})
	return client
}

func (c *P2PClient) Start() {
	c.startOnce.Do(func() {
		c.startWorker(c.controlWorker)
		c.startWorker(c.attemptWorker)
		for range p2pPunchWorkers {
			c.startWorker(c.punchWorker)
		}
		for range p2pPromotionWorkers {
			c.startWorker(c.promotionWorker)
		}
		c.startWorker(c.maintenanceLoop)
		c.startPhase2()
		c.register()
		c.mu.Lock()
		c.netChangeCandidates = append([]net.UDPAddr{}, c.registeredLocal...)
		c.mu.Unlock()
	})
}

func (c *P2PClient) startWorker(worker func()) {
	c.workers.Add(1)
	go func() {
		defer c.workers.Done()
		worker()
	}()
}

// Close stops every P2P goroutine. It is safe to call more than once.
func (c *P2PClient) Close() {
	c.closeOnce.Do(func() {
		c.closed.Store(true)
		// Packet-path consumers must stop treating any peer as direct as soon
		// as this client begins shutting down.
		c.destinations.Store(nil)
		c.stopPhase2()
		c.cancel()
		c.mu.Lock()
		for _, session := range c.sessions {
			session.signalDone()
		}
		c.mu.Unlock()
		c.workers.Wait()
		// A worker may have published a final index while cancellation raced.
		c.destinations.Store(nil)
	})
}

func (s *P2PSession) signalDone() {
	if s == nil || s.done == nil {
		return
	}
	s.doneOnce.Do(func() { close(s.done) })

}

// EnqueueMessage bounds untrusted control-plane work instead of creating one
// goroutine per datagram.
func (c *P2PClient) EnqueueMessage(msg *P2PMessage) bool {
	if msg == nil {
		return false
	}
	select {
	case <-c.ctx.Done():
		return false
	case c.controlQueue <- p2pControlEvent{message: msg}:
		return true
	default:
		c.droppedControl.Add(1)
		return false
	}
}

// EnqueuePunch copies the fixed-size authenticated punch into a bounded queue.
func (c *P2PClient) EnqueuePunch(packet []byte, addr *net.UDPAddr) bool {
	if len(packet) != 41 || addr == nil {
		return false
	}
	event := p2pControlEvent{addr: normalizeUDPAddr(*addr)}
	copy(event.punch[:], packet)
	select {
	case <-c.ctx.Done():
		return false
	case c.controlQueue <- event:
		return true
	default:
		c.droppedControl.Add(1)
		return false
	}

}

func (c *P2PClient) controlWorker() {
	for {
		select {
		case <-c.ctx.Done():
			return
		case event := <-c.controlQueue:
			if event.message != nil {
				c.HandleMessage(event.message)
				continue
			}
			c.HandlePunch(event.punch[:], &event.addr)
		}
	}

}

func (c *P2PClient) attemptWorker() {
	for {
		select {
		case <-c.ctx.Done():
			return
		case peerID := <-c.attemptQueue:
			c.tryP2PByID(peerID)
		}
	}
}

func (c *P2PClient) getDefaultLocalIP() net.IP {
	return defaultRouteSource("udp4", "8.8.8.8:80")
}

// getDefaultLocalIP6 is the IPv6 source address the kernel would use for the
// internet: the preferred global address of the uplink, never a deprecated,
// unique-local or IMS-only one.
func (c *P2PClient) getDefaultLocalIP6() net.IP {
	return defaultRouteSource("udp6", "[2001:4860:4860::8888]:80")
}

// defaultRouteSource asks the routing table for the source address towards
// target. Connecting a UDP socket sends nothing.
func defaultRouteSource(network, target string) net.IP {
	// Protected (Android), so the route lookup is the physical network's,
	// not the tunnel's.
	conn, err := sockprotect.Dialer(nil).Dial(network, target)
	if err != nil {
		return nil
	}
	defer conn.Close()
	if localAddr, ok := conn.LocalAddr().(*net.UDPAddr); ok {
		if ip4 := localAddr.IP.To4(); ip4 != nil {
			return append(net.IP(nil), ip4...)
		}
		return append(net.IP(nil), localAddr.IP...)
	}
	return nil
}

// p2pLocalInterface is the subset of an interface candidate collection needs.
type p2pLocalInterface struct {
	name  string
	flags net.Flags
	ips   []net.IP
}

// p2pSkippedInterfacePrefixes are tunnels and bridges whose addresses are
// unreachable for a peer on another network: announcing them only spends
// punch targets.
var p2pSkippedInterfacePrefixes = []string{"utun", "ipsec", "bridge", "tailscale", "wg"}

// p2pSkipPPP skips ppp interfaces where they are VPN tunnels (macOS,
// Windows). On Linux they are the uplink: OpenWrt's pppoe-wan carries the
// public IPv4 and the global IPv6 of PPPoE broadband (the norm in China), and
// ppp0 is a 3G/4G modem.
var p2pSkipPPP = runtime.GOOS != "linux" && runtime.GOOS != "android"

var p2pSharedAddressSpace = netip.MustParsePrefix("100.64.0.0/10")

// p2pIPv4ServiceContinuity is 192.0.0.0/29: the DS-Lite B4 and 464XLAT CLAT
// addresses (Android's v4-rmnet*), never reachable from another network.
var p2pIPv4ServiceContinuity = netip.MustParsePrefix("192.0.0.0/29")

func (c *P2PClient) collectLocalCandidates(port int) []net.UDPAddr {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	local := make([]p2pLocalInterface, 0, len(ifaces))
	for _, iface := range ifaces {
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		entry := p2pLocalInterface{name: iface.Name, flags: iface.Flags}
		for _, addr := range addrs {
			switch v := addr.(type) {
			case *net.IPNet:
				entry.ips = append(entry.ips, v.IP)
			case *net.IPAddr:
				entry.ips = append(entry.ips, v.IP)
			}
		}
		local = append(local, entry)
	}
	if preferred := conn.PreferredIPv6Interface(); preferred != "" {
		keepIPv6OnInterface(local, preferred)
	}
	dropOverlayAddrs(local, c.overlayAddr)
	return filterLocalCandidates(c.getDefaultLocalIP(), c.getDefaultLocalIP6(), local, c.tunName(), port)
}

// overlayAddr reports whether ip is one of the tunnel's own addresses
// (Device.SetOwnAddresses: the configured Interface.Addresses, which the
// utun carries). The tunnel interface is skipped by name; this also keeps
// the overlay addresses out when the interface has a name the skip list does
// not know (an app's tunnel, a renamed TUN). It is an exact match on purpose:
// WireGuard's routes to the hub also hold Local Access LANs shared by other
// sites (192.168.1.0/24, 192.168.88.0/24) and, on a config without
// AllowedIPs, 0.0.0.0/0, so a route lookup would drop this device's own
// physical LAN address.
func (c *P2PClient) overlayAddr(ip net.IP) bool {
	if c.device == nil {
		return false
	}
	own := c.device.ownAddrs.Load()
	if own == nil {
		return false
	}
	addr, ok := netip.AddrFromSlice(ip)
	if !ok {
		return false
	}
	addr = addr.Unmap()
	for _, a := range *own {
		if a == addr {
			return true
		}
	}
	return false
}

// dropOverlayAddrs removes the addresses overlay reports from ifaces.
func dropOverlayAddrs(ifaces []p2pLocalInterface, overlay func(net.IP) bool) {
	for i := range ifaces {
		ips := ifaces[i].ips[:0]
		for _, ip := range ifaces[i].ips {
			if !overlay(ip) {
				ips = append(ips, ip)
			}
		}
		ifaces[i].ips = ips
	}
}

// The IPv6 socket is pinned to the route's interface on macOS. Do not spend
// the two advertised IPv6 slots on global addresses from other interfaces.
func keepIPv6OnInterface(ifaces []p2pLocalInterface, preferred string) {
	for i := range ifaces {
		if ifaces[i].name == preferred {
			continue
		}
		ips := ifaces[i].ips[:0]
		for _, ip := range ifaces[i].ips {
			if ip.To4() != nil {
				ips = append(ips, ip)
			}
		}
		ifaces[i].ips = ips
	}
}

func (c *P2PClient) tunName() string {
	if c.device == nil || c.device.tun.device == nil {
		return ""
	}
	name, err := c.device.tun.device.Name()
	if err != nil {
		return ""
	}
	return name
}

// filterLocalCandidates keeps addresses a peer could plausibly reach: the
// default-route address first (when it belongs to an eligible interface),
// then at most p2pMaxIPv4Candidates other IPv4 interface addresses, then at
// most p2pMaxIPv6Candidates IPv6 addresses ranked default-route source,
// global, unique-local. The cap keeps registration and relayed punch intents
// below a typical UDP path MTU on hosts with many virtual interfaces. IPv6 is
// the direct path that survives carrier-grade NAT, so the slots must not go
// to addresses no peer can reach.
func filterLocalCandidates(defaultIP, defaultIP6 net.IP, ifaces []p2pLocalInterface, ownTun string, port int) []net.UDPAddr {
	preferred := make([]net.IP, 0, 4)
	var virtual []net.IP
	for _, iface := range ifaces {
		if iface.flags&net.FlagUp == 0 || iface.flags&net.FlagLoopback != 0 || isSkippedCandidateInterface(iface.name, ownTun) {
			continue
		}
		for _, ip := range iface.ips {
			if isUsefulLocalCandidateIP(ip) {
				if isVirtualCandidateInterface(iface.name) {
					virtual = append(virtual, ip)
				} else {
					preferred = append(preferred, ip)
				}
			}
		}
	}
	eligible := append(preferred, virtual...)

	candidates := make([]net.UDPAddr, 0, 4)
	if defaultIP != nil {
		for _, ip := range eligible {
			if ip.Equal(defaultIP) {
				appendPunchCandidate(&candidates, net.UDPAddr{IP: ip, Port: port}, nil)
				break
			}
		}
	}
	var v6 [3][]net.IP // default-route source, global, unique-local
	for _, ip := range eligible {
		switch {
		case ip.To4() != nil:
			if len(candidates) < p2pMaxIPv4Candidates {
				appendPunchCandidate(&candidates, net.UDPAddr{IP: ip, Port: port}, nil)
			}
		case defaultIP6 != nil && ip.Equal(defaultIP6):
			v6[0] = append(v6[0], ip)
		case isUniqueLocalIPv6(ip):
			v6[2] = append(v6[2], ip)
		default:
			v6[1] = append(v6[1], ip)
		}
	}
	ipv6 := 0
	for _, rank := range v6 {
		for _, ip := range rank {
			if ipv6 >= p2pMaxIPv6Candidates {
				return candidates
			}
			before := len(candidates)
			appendPunchCandidate(&candidates, net.UDPAddr{IP: ip, Port: port}, nil)
			ipv6 += len(candidates) - before
		}
	}
	return candidates
}

// Container and VM interfaces can number in the hundreds. Keep their
// candidates as a fallback, after physical LAN and WAN addresses.
func isVirtualCandidateInterface(name string) bool {
	name = strings.ToLower(name)
	for _, prefix := range [...]string{"veth", "docker", "podman", "virbr", "vboxnet", "vmnet"} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

func isUniqueLocalIPv6(ip net.IP) bool {
	ip16 := ip.To16()
	return ip.To4() == nil && ip16 != nil && ip16[0]&0xfe == 0xfc
}

func isSkippedCandidateInterface(name, ownTun string) bool {
	if name == "" {
		return false
	}
	if ownTun != "" && name == ownTun {
		return true
	}
	lower := strings.ToLower(name)
	if p2pSkipPPP && strings.HasPrefix(lower, "ppp") {
		return true
	}
	for _, prefix := range p2pSkippedInterfacePrefixes {
		if strings.HasPrefix(lower, prefix) {
			return true
		}
	}
	return false
}

func isUsefulLocalCandidateIP(ip net.IP) bool {
	if ip == nil {
		return false
	}
	if ip4 := ip.To4(); ip4 != nil {
		ip = ip4
	} else {
		ip = ip.To16()
	}
	if ip == nil {
		return false
	}
	if ip.IsUnspecified() || ip.IsLoopback() || ip.IsMulticast() || ip.IsLinkLocalUnicast() {
		return false
	}
	// Carrier-grade NAT and overlay (Tailscale-style) space is never a path
	// another site can reach directly.
	if addr, ok := netip.AddrFromSlice(ip); ok &&
		(p2pSharedAddressSpace.Contains(addr.Unmap()) || p2pIPv4ServiceContinuity.Contains(addr.Unmap())) {
		return false
	}
	return true
}

// SetExtraCandidates replaces the extra reachable addresses (e.g. a router
// port mapping) and announces them on the next maintenance tick.
func (c *P2PClient) SetExtraCandidates(addrs []net.UDPAddr) {
	copied := append([]net.UDPAddr(nil), addrs...)
	c.extraCandidates.Store(&copied)
	c.reregister.Store(true)
}

// announcedCandidates is what Register would announce now; local is the
// interface candidates alone, without the extra (port-mapped) ones.
func (c *P2PClient) announcedCandidates() (candidates []net.UDPAddr, localAddr net.UDPAddr, local []net.UDPAddr) {
	c.device.net.RLock()
	port := int(c.device.net.port)
	c.device.net.RUnlock()

	collect := c.localCandidates
	if collect == nil {
		collect = c.collectLocalCandidates
	}
	candidates = collect(port)
	local = append([]net.UDPAddr(nil), candidates...)
	if extra := c.extraCandidates.Load(); extra != nil {
		for _, candidate := range *extra {
			appendPunchCandidate(&candidates, candidate, nil)
		}
	}
	if len(candidates) > 0 {
		localAddr = candidates[0]
	} else {
		localAddr = net.UDPAddr{IP: net.IPv4zero, Port: port}
	}
	return candidates, localAddr, local
}

func (c *P2PClient) register() {
	c.reregister.Store(false)
	candidates, localAddr, local := c.announcedCandidates()
	c.refreshIPv6Source(local)
	c.mu.Lock()
	if c.lastRegister.Load() != 0 && !sameCandidateNetworks(c.registered, candidates) {
		// An interface, route or port mapping changed. Another order, or a
		// new temporary IPv6 address in the same /64, is the same network:
		// a new epoch would void every pair's 30-minute hold and spend a
		// new punch budget on the same NATs. The Register below still
		// tells the coordinator the new addresses.
		c.requestEpochLocked(time.Now(), "announced candidates changed")
	}
	c.localAddr = localAddr
	c.registered = append([]net.UDPAddr(nil), candidates...)
	c.registeredLocal = local
	c.registerSeq.Add(1)
	c.registerAt = time.Now()
	c.mu.Unlock()

	msg := c.registerMessage(candidates, localAddr)
	c.logf("[P2P] Registering with server using local=%v candidates=%d", localAddr, len(candidates))
	c.lastRegister.Store(time.Now().UnixNano())
	c.sendToServer(msg)
}

// refreshIPv6Source keeps the macOS IPv6 socket sending from one of the
// IPv6 addresses this Register announces: peers punch towards those, and a
// stateful firewall in front of a peer drops replies from any other source.
// The socket's source is pinned when it opens (conn.repinIPv6Source), and a
// new address in the same /64 reopens nothing (it is not a move).
func (c *P2PClient) refreshIPv6Source(local []net.UDPAddr) {
	if c.device == nil {
		return
	}
	// Not nil even when empty: nil asks only about a vanished source.
	announced := make([]netip.Addr, 0, p2pMaxIPv6Candidates)
	for _, candidate := range local {
		if addr, ok := netip.AddrFromSlice(candidate.IP); ok && !addr.Unmap().Is4() {
			announced = append(announced, addr)
		}
	}
	if c.device.RefreshIPv6Source(announced) {
		c.logf("[P2P] IPv6 source re-pinned to an announced address")
	}
}

func (c *P2PClient) registerMessage(candidates []net.UDPAddr, localAddr net.UDPAddr) *P2PMessage {
	msg := &P2PMessage{
		Subtype: P2PSubtypeRegister,
		Payload: EncodeP2PCandidatePayload(candidates),
	}
	copy(msg.PublicKey[:], c.myPublicKey[:])
	msg.SetLocalAddr(&localAddr)
	return msg
}

// registerDue reports whether the maintenance loop should register again:
// until the coordinator assigned an ID, when the candidate set changed, when
// punch requests wait on a Register whose RegisterAck was lost, and
// periodically so a restarted coordinator relearns LAN and port-mapped
// candidates (Register is idempotent on the hub).
func (c *P2PClient) registerDue(now time.Time) bool {
	c.mu.RLock()
	myID := c.myID
	c.mu.RUnlock()
	if myID == 0 {
		return true
	}
	if c.reregister.Swap(false) {
		return true
	}
	if c.registerForPendingDue() {
		return true
	}
	return sinceWall(now, c.lastRegister.Load()) >= p2pReregisterInterval
}

// registerForPendingDue reports whether punch requests wait on a Register
// that has gone unanswered for p2pRegisterAckWait: its RegisterAck (plain
// UDP control) was lost, and only a RegisterAck sends them.
func (c *P2PClient) registerForPendingDue() bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return len(c.pendingPunch) > 0 && c.ackedSeq < c.registerSeq.Load() &&
		time.Since(c.registerAt) >= p2pRegisterAckWait
}

// sinceWall is how long before now the wall-clock stamp (UnixNano) was. A
// clock that stepped back makes that negative; it counts as long ago, so
// nothing waits for the clock to catch up.
func sinceWall(now time.Time, stamp int64) time.Duration {
	if d := now.Sub(time.Unix(0, stamp)); d >= 0 {
		return d
	}
	return math.MaxInt64
}

// defaultRouteChanged reports whether the default-route source addresses
// moved since the previous call (Wi-Fi to LTE, a new lease): the device may
// now leave through another NAT. Connecting two UDP sockets sends nothing.
func (c *P2PClient) defaultRouteChanged() bool {
	ip, ip6 := c.getDefaultLocalIP(), c.getDefaultLocalIP6()
	c.mu.Lock()
	defer c.mu.Unlock()
	changed := c.routeSeen && (!ip.Equal(c.routeIP) || !ip6.Equal(c.routeIP6))
	c.routeIP, c.routeIP6, c.routeSeen = ip, ip6, true
	return changed
}

func (c *P2PClient) HandleMessage(msg *P2PMessage) {
	switch msg.Subtype {
	case P2PSubtypeRegisterAck:
		c.handleRegisterAck(msg)
	case P2PSubtypePeerList:
		c.handlePeerList(msg)
	case P2PSubtypePunchRelay:
		c.handlePunchRelay(msg)
	case P2PSubtypePeerNames:
		c.handlePeerNames(msg)
	case P2PSubtypeHubCaps:
		c.handleHubCaps(msg)
	case P2PSubtypePunchDecline:
		c.handlePunchDecline(msg)
	case P2PSubtypeHeartbeat:
	}
}

// handlePeerNames merges the coordinator's device names:
// [count:2] then per peer [pubkey:32][len:1][name:len].
func (c *P2PClient) handlePeerNames(msg *P2PMessage) {
	payload := msg.Payload
	if len(payload) < 2 {
		return
	}
	count := int(binary.BigEndian.Uint16(payload[0:2]))
	offset := 2
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.peerNames == nil {
		c.peerNames = make(map[NoisePublicKey]string)
	}
	for i := 0; i < count && len(c.peerNames) <= p2pMaxPeerListEntries; i++ {
		if offset+33 > len(payload) {
			return
		}
		var key NoisePublicKey
		copy(key[:], payload[offset:offset+32])
		n := int(payload[offset+32])
		offset += 33
		if offset+n > len(payload) {
			return
		}
		name := strings.TrimSpace(strings.ToValidUTF8(string(payload[offset:offset+n]), ""))
		offset += n
		if key.IsZero() {
			continue
		}
		if name == "" {
			delete(c.peerNames, key)
			continue
		}
		c.peerNames[key] = name
	}
}

// PeerName is the coordinator's name for the device with key, or "".
func (c *P2PClient) PeerName(key NoisePublicKey) string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.peerNames[key]
}

func (c *P2PClient) handleRegisterAck(msg *P2PMessage) {
	now := time.Now()
	c.mu.Lock()
	previousID := c.myID
	c.myID = msg.TargetID
	c.observedAddr = normalizeUDPAddr(msg.ObservedAddr())
	observedAddr := c.observedAddr
	if isUsablePunchAddr(observedAddr) && !equalUDPAddr(observedAddr, c.epochObs) {
		c.epochObs = observedAddr
		c.requestEpochLocked(now, "coordinator observed a new address")
	}
	// Under mu, so an attempt that sees this as unanswered is still in
	// pending when it is taken.
	c.ackedSeq = c.registerSeq.Load()
	pending := c.pendingPunch
	c.pendingPunch = nil
	c.mu.Unlock()

	if previousID != 0 && previousID != msg.TargetID {
		c.logf("[P2P] Coordinator renumbered this device %d -> %d (coordinator restart)", previousID, msg.TargetID)
	}
	c.logf("[P2P] Registered with server. My ID: %d observed=%v", msg.TargetID, observedAddr)
	c.requestPeerList()
	c.phase2Resync(previousID != 0 && previousID != msg.TargetID)
	c.phase2Tick()
	for peerID := range pending {
		c.mu.Lock()
		peer := c.peers[peerID]
		waiting := peer != nil && peer.State == P2PStateTrying && c.sessions[peerID] == nil
		if waiting && c.isRelayPinnedOrDeniedLocked(peer.AssignedIP) {
			// Pinned or denied while the request waited: end the attempt
			// as tryP2PByID would have refused it.
			waiting = false
			peer.State = P2PStateFailed
			peer.LastUsed = now
			c.setRetryGateLocked(peer)
			c.rebuildIndexesLocked()
		}
		c.mu.Unlock()
		if waiting {
			c.sendPunchRequest(peerID)
		}
	}
}

func (c *P2PClient) requestPeerList() {
	msg := &P2PMessage{Subtype: P2PSubtypePeerList}
	copy(msg.PublicKey[:], c.myPublicKey[:])
	c.lastPeerList.Store(time.Now().UnixNano())
	c.sendToServer(msg)
}

// startEpochLocked starts a network epoch: failed pairs may be tried again
// at once (their NATs or ours changed), and the exit node and recent peers
// are punched once the peer list is known. c.mu must be held.
func (c *P2PClient) startEpochLocked(now time.Time, reason string) {
	c.epoch++
	c.epochAt = now
	c.epochReason = reason
	c.epochDeferred = ""
	c.prewarmDue = true
	c.idleSpent = 0
	for _, peer := range c.peers {
		if peer.State == P2PStateTrying {
			continue
		}
		peer.PunchAttempts = 0
		if gate := c.attemptGates[peer.ID]; gate != nil && peer.State == P2PStateFailed {
			gate.Store(c.retryAtLocked(peer).UnixNano())
		}
	}
	c.sweepEpochLocked(reason)
	c.logf("[P2P] Network epoch %d: %s (%d idle peer(s) queued)", c.epoch, reason, len(c.sweep))
}

// requestEpochLocked starts an epoch for reason, or, within p2pEpochMinGap
// of the last start, leaves it to the maintenance tick once the gap passed
// (the latest reason wins). c.mu must be held.
func (c *P2PClient) requestEpochLocked(now time.Time, reason string) {
	if !c.epochAt.IsZero() && now.Sub(c.epochAt) < p2pEpochMinGap && !now.Before(c.epochAt) {
		if c.epochDeferred == "" {
			c.logf("[P2P] New network epoch (%s) waits until %s after the last one", reason, p2pEpochMinGap)
		}
		c.epochDeferred = reason
		return
	}
	c.startEpochLocked(now, reason)
}

// SetPrewarmPeers names peers (the selected exit node) to punch at the start
// of every network epoch, before traffic asks for them. They are also exempt
// from the 30-minute pair hold (retryAtLocked) and the idle trim.
func (c *P2PClient) SetPrewarmPeers(keys []NoisePublicKey) {
	c.mu.Lock()
	c.prewarmKeys = append([]NoisePublicKey(nil), keys...)
	for _, key := range keys {
		if id, ok := c.peerKeyIndex[key]; ok {
			if peer := c.peers[id]; peer != nil && peer.State == P2PStateFailed {
				// A hold set before the exit was selected ends sooner.
				c.setRetryGateLocked(peer)
			}
		}
	}
	c.mu.Unlock()
}

// isPrewarmKeyLocked reports whether key is a pre-warmed peer (the selected
// exit node). c.mu must be held.
func (c *P2PClient) isPrewarmKeyLocked(key NoisePublicKey) bool {
	if key.IsZero() {
		return false
	}
	for _, k := range c.prewarmKeys {
		if k.Equals(key) {
			return true
		}
	}
	return false
}

// noteDirectPeerLocked records that peer key had a direct path at now.
// c.mu must be held.
func (c *P2PClient) noteDirectPeerLocked(key NoisePublicKey, now time.Time) {
	if key.IsZero() {
		return
	}
	if c.recentPeers == nil {
		c.recentPeers = make(map[NoisePublicKey]time.Time)
	}
	c.recentPeers[key] = now
	for len(c.recentPeers) > p2pMaxRecentPeers {
		var oldest NoisePublicKey
		var oldestAt time.Time
		for k, at := range c.recentPeers {
			if oldestAt.IsZero() || at.Before(oldestAt) {
				oldest, oldestAt = k, at
			}
		}
		delete(c.recentPeers, oldest)
	}
}

// prewarm runs the epoch-start punches from the maintenance tick after the
// peer list arrived (it may come in several chunks). Each goes through
// tryP2PByID, so gates, pins and running attempts apply.
func (c *P2PClient) prewarm(now time.Time) {
	if c.onTCPFallback() {
		return // UDP is likely blocked; pre-warm once the link is back on UDP
	}
	c.mu.Lock()
	if !c.prewarmDue || c.myID == 0 || len(c.peers) == 0 {
		c.mu.Unlock()
		return
	}
	c.prewarmDue = false
	keys := append([]NoisePublicKey(nil), c.prewarmKeys...)
	for key, at := range c.recentPeers {
		if now.Sub(at) > p2pRecentPeerWindow {
			delete(c.recentPeers, key)
			continue
		}
		keys = append(keys, key)
	}
	var ids []uint32
	seen := make(map[uint32]struct{}, len(keys))
	for _, key := range keys {
		id, ok := c.peerKeyIndex[key]
		if _, dup := seen[id]; !ok || dup {
			continue
		}
		seen[id] = struct{}{}
		if peer := c.peers[id]; peer != nil && peer.State != P2PStateTrying && peer.State != P2PStateEstablished {
			ids = append(ids, id)
		}
	}
	c.mu.Unlock()
	c.queueIdleAttempts(ids)
}

func (c *P2PClient) handlePeerList(msg *P2PMessage) {
	if len(msg.Payload) < 4 {
		return
	}
	count := binary.BigEndian.Uint32(msg.Payload[0:4])
	if count > p2pMaxPeerListEntries || uint64(len(msg.Payload)) < 4+uint64(count)*78 {
		return
	}

	now := time.Now()
	c.mu.Lock()
	if c.peers == nil {
		c.peers = make(map[uint32]*DiscoveredPeer)
	}
	if c.peerKeyIndex == nil {
		c.peerKeyIndex = make(map[NoisePublicKey]uint32)
	}
	if c.attemptGates == nil {
		c.attemptGates = make(map[uint32]*atomic.Int64)
	}
	renumbered := false
	var retry []uint32
	offset := 4
	for i := uint32(0); i < count; i++ {
		peerID := binary.BigEndian.Uint32(msg.Payload[offset:])
		var publicKey NoisePublicKey
		copy(publicKey[:], msg.Payload[offset+4:offset+36])
		localAddr := normalizeUDPAddr(net.UDPAddr{
			IP:   append(net.IP(nil), msg.Payload[offset+36:offset+52]...),
			Port: int(binary.BigEndian.Uint16(msg.Payload[offset+52:])),
		})
		observedAddr := normalizeUDPAddr(net.UDPAddr{
			IP:   append(net.IP(nil), msg.Payload[offset+54:offset+70]...),
			Port: int(binary.BigEndian.Uint16(msg.Payload[offset+70:])),
		})
		assignedIP := append(net.IP(nil), msg.Payload[offset+74:offset+78]...)

		// Do not let a recycled ID silently replace an active authenticated
		// session. A later maintenance refresh can rediscover it safely.
		if peer := c.peers[peerID]; peer != nil && !peer.PublicKey.IsZero() && !publicKey.IsZero() &&
			!peer.PublicKey.Equals(publicKey) && (peer.State == P2PStateTrying || peer.State == P2PStateEstablished) {
			offset += 78
			continue
		}
		if c.renumberPeerLocked(publicKey, peerID) {
			renumbered = true
		}

		peer, ok := c.peers[peerID]
		if !ok {
			peer = &DiscoveredPeer{
				ID:       peerID,
				State:    P2PStateDiscovered,
				LastUsed: now,
			}
			c.peers[peerID] = peer
			// A new peer is punched by the idle sweep (where it runs),
			// traffic or not.
			if msg.Payload[offset+73] == 1 {
				c.sweepIdleLocked(peerID)
			}
		}
		// A failed peer that reconnected (the coordinator sees it at a new
		// public address) gets a fresh attempt instead of waiting out the
		// backoff earned while it was unreachable.
		if ok && peer.State == P2PStateFailed && udpAddrMoved(peer.ObservedAddr, observedAddr) {
			peer.State = P2PStateDiscovered
			peer.PunchAttempts = 0
			if gate := c.attemptGates[peerID]; gate != nil {
				gate.Store(0)
			}
			retry = append(retry, peerID)
			c.sweepIdleLocked(peerID)
		}

		peer.PublicKey = publicKey
		peer.LocalAddr = localAddr
		peer.ObservedAddr = observedAddr
		peer.NATType = NATType(msg.Payload[offset+72])
		peer.P2PCapable = msg.Payload[offset+73] == 1
		peer.AssignedIP = assignedIP
		peer.LastSeen = now
		if _, ok := c.attemptGates[peerID]; !ok {
			c.attemptGates[peerID] = new(atomic.Int64)
		}
		if !publicKey.IsZero() {
			c.peerKeyIndex[publicKey] = peerID
		}
		offset += 78
	}

	c.rebuildIndexesLocked()
	c.mu.Unlock()

	if renumbered {
		// Peers moving to new IDs means the coordinator restarted and lost
		// our candidates as well, and our NAT report (sent again after the
		// RegisterAck).
		c.phase2.mu.Lock()
		c.phase2.resync = true
		c.phase2.mu.Unlock()
		c.reregister.Store(true)
	}
	c.queueIdleAttempts(retry)
	c.logf("[P2P] Discovered %d peers", count)
}

// udpAddrMoved reports whether a known address changed; learning an address
// for the first time is not a move.
func udpAddrMoved(prev, next net.UDPAddr) bool {
	if prev.IP == nil || prev.IP.IsUnspecified() || prev.Port == 0 {
		return false
	}
	return !prev.IP.Equal(next.IP) || prev.Port != next.Port
}

// renumberPeerLocked moves the entry known for publicKey to newID when the
// coordinator assigned that key a new ID (it renumbers after a restart or an
// idle expiry). The stale ID is dropped: punch requests to it would be
// silently discarded by the coordinator, and two entries for one VPN IP make
// the destination index pick either. An established direct path survives the
// move because the WireGuard peer is keyed by public key, not coordinator ID.
func (c *P2PClient) renumberPeerLocked(publicKey NoisePublicKey, newID uint32) bool {
	if publicKey.IsZero() {
		return false
	}
	oldID, ok := c.peerKeyIndex[publicKey]
	if !ok || oldID == newID {
		return false
	}
	old := c.peers[oldID]
	delete(c.peerKeyIndex, publicKey)
	if old == nil || !old.PublicKey.Equals(publicKey) {
		return false
	}
	c.discardSessionLocked(oldID)
	if replaced := c.peers[newID]; replaced != nil {
		c.discardSessionLocked(newID)
	}
	delete(c.peers, oldID)
	if old.State == P2PStateTrying {
		// The attempt was addressed to the stale ID; let traffic start a new
		// one against the current ID.
		old.State = P2PStateDiscovered
	}
	old.ID = newID
	c.peers[newID] = old
	if gate := c.attemptGates[oldID]; gate != nil {
		c.attemptGates[newID] = gate
		delete(c.attemptGates, oldID)
	}
	c.peerKeyIndex[publicKey] = newID
	c.logf("[P2P] Peer %d renumbered to %d by the coordinator", oldID, newID)
	return true
}

// forgetUnlistedPeersLocked drops discovery entries the coordinator has not
// listed for p2pPeerForgetAfter. Active attempts and direct paths are left to
// their own timeouts.
func (c *P2PClient) forgetUnlistedPeersLocked(now time.Time) bool {
	changed := false
	for id, peer := range c.peers {
		if peer.State == P2PStateTrying || peer.State == P2PStateEstablished ||
			peer.LastSeen.IsZero() || now.Sub(peer.LastSeen) <= p2pPeerForgetAfter {
			continue
		}
		c.discardSessionLocked(id)
		delete(c.peers, id)
		delete(c.attemptGates, id)
		changed = true
	}
	return changed
}

// rebuildIndexesLocked publishes immutable lookup tables for packet-path
// readers. Peers already negotiating or established are intentionally absent
// from destinations: their packets must not pay for time reads, atomics, or
// redundant negotiation attempts.
func (c *P2PClient) rebuildIndexesLocked() {
	if c.attemptGates == nil {
		c.attemptGates = make(map[uint32]*atomic.Int64)
	}
	peerKeyIndex := make(map[NoisePublicKey]uint32, len(c.peers))
	destinationIndex := &p2pDestinationIndex{
		byIP:       make(map[netip.Addr]p2pDestination, len(c.peers)),
		directByIP: make(map[netip.Addr]struct{}, len(c.peers)),
	}
	for _, peer := range c.peers {
		if !peer.PublicKey.IsZero() {
			peerKeyIndex[peer.PublicKey] = peer.ID
		}
		if peer.State == P2PStateEstablished && !peer.PublicKey.IsZero() {
			if addr, ok := ipv4Netip(peer.AssignedIP); ok {
				destinationIndex.directByIP[addr] = struct{}{}
			}
		}
		if !peer.P2PCapable || peer.State == P2PStateTrying || peer.State == P2PStateEstablished ||
			(!c.serverPeerKey.IsZero() && peer.PublicKey.Equals(c.serverPeerKey)) {
			continue
		}
		addr, ok := ipv4Netip(peer.AssignedIP)
		if !ok {
			continue
		}
		gate := c.attemptGates[peer.ID]
		if gate == nil {
			gate = new(atomic.Int64)
			c.attemptGates[peer.ID] = gate
		}
		destinationIndex.byIP[addr] = p2pDestination{peerID: peer.ID, gate: gate}
	}
	c.peerKeyIndex = peerKeyIndex
	c.destinations.Store(destinationIndex)
}

// HasDirectPathToIP is safe on the packet path: the immutable index is
// replaced when a P2P connection is established or torn down.
func (c *P2PClient) HasDirectPathToIP(addr netip.Addr) bool {
	if c.closed.Load() {
		return false
	}
	index := c.destinations.Load()
	if index == nil {
		return false
	}
	_, ok := index.directByIP[addr]
	return ok
}

func (c *P2PClient) setRetryGateLocked(peer *DiscoveredPeer) {
	if peer == nil || c.attemptGates == nil {
		return
	}
	if gate := c.attemptGates[peer.ID]; gate != nil {
		gate.Store(c.retryAtLocked(peer).UnixNano())
	}
}

// retryAtLocked is when this side may next ask for a punch to peer: after
// the usual backoff, and, when a punch failed in this epoch towards the same
// peer endpoint, not before p2pPairRetryHold has passed. c.mu must be held.
func (c *P2PClient) retryAtLocked(peer *DiscoveredPeer) time.Time {
	at := peer.LastUsed.Add(p2pRetryDelay(peer.PunchAttempts + peer.declines))
	if window := peer.punchRequestedAt.Add(p2pCoordinatorWindow); window.After(at) {
		// The coordinator would not answer a repeat inside its window.
		at = window
	}
	if peer.declineUntil.After(at) {
		at = peer.declineUntil
	}
	if result, ok := c.pairMemory[peer.PublicKey]; ok && !peer.PublicKey.IsZero() &&
		result.epoch == c.epoch && result.peerObserved == peer.ObservedAddr.String() {
		hold := p2pPairRetryHold
		if c.isPrewarmKeyLocked(peer.PublicKey) {
			// The selected exit node: its traffic leaves through the
			// underlay instead while it is held, so retry it like before
			// the pair hold.
			hold = p2pRetryMaxDelay
		}
		if until := result.failedAt.Add(hold); until.After(at) {
			at = until
		}
	}
	return at
}

// rememberFailureLocked records a failed punch towards peer at observed.
// c.mu must be held.
func (c *P2PClient) rememberFailureLocked(peer *DiscoveredPeer, observed net.UDPAddr, now time.Time) {
	if peer == nil || peer.PublicKey.IsZero() {
		return
	}
	if c.pairMemory == nil {
		c.pairMemory = make(map[NoisePublicKey]p2pPairResult)
	}
	if len(c.pairMemory) >= p2pMaxPeerListEntries {
		for key, result := range c.pairMemory {
			if result.epoch != c.epoch || now.Sub(result.failedAt) >= p2pPairRetryHold {
				delete(c.pairMemory, key)
			}
		}
	}
	observed = normalizeUDPAddr(observed)
	c.pairMemory[peer.PublicKey] = p2pPairResult{
		epoch:        c.epoch,
		peerObserved: observed.String(),
		failedAt:     now,
	}
}

func ipv4Netip(ip net.IP) (netip.Addr, bool) {
	ip4 := ip.To4()
	if ip4 == nil {
		return netip.Addr{}, false
	}
	return netip.AddrFrom4([4]byte(ip4)), true
}

func (c *P2PClient) TryP2P(peerID uint32) bool {
	return c.tryP2PByID(peerID)
}

// ObserveDestination is called from the TUN hot path. It performs only a
// lock-free immutable-map lookup and an atomic cooldown check. The first
// packet keeps using the relay while a bounded worker negotiates a direct
// path; it is never delayed by hole punching.
func (c *P2PClient) ObserveDestination(dst []byte) {
	index := c.destinations.Load()
	if index == nil {
		return
	}
	var addr netip.Addr
	switch len(dst) {
	case net.IPv4len:
		addr = netip.AddrFrom4([4]byte(dst))
	case net.IPv6len:
		addr = netip.AddrFrom16([16]byte(dst))
	default:
		return
	}
	destination, ok := index.byIP[addr]
	if !ok || destination.gate == nil {
		return
	}

	now := time.Now()
	next := destination.gate.Load()
	if next > now.UnixNano() || !destination.gate.CompareAndSwap(next, now.Add(p2pAttemptGateInterval).UnixNano()) {
		return
	}
	if !c.queueP2PAttempt(destination.peerID) {
		destination.gate.Store(now.UnixNano())
	}
}

func (c *P2PClient) queueP2PAttempt(peerID uint32) bool {
	if c.ctx == nil || c.attemptQueue == nil {
		return false
	}
	select {
	case <-c.ctx.Done():
		return false
	case c.attemptQueue <- peerID:
		return true
	default:
		c.droppedAttempts.Add(1)
		return false
	}
}

func (c *P2PClient) tryP2PByID(peerID uint32) bool {
	c.mu.Lock()
	peer, ok := c.peers[peerID]
	if !ok || !peer.P2PCapable || peer.PublicKey.IsZero() ||
		len(peer.AssignedIP.To4()) != net.IPv4len || peer.PublicKey.Equals(c.serverPeerKey) {
		c.mu.Unlock()
		return false
	}
	// Phase-3 residual #1: a relay-pinned (scoped allow) or denied peer must never
	// be promoted to a direct tunnel — it stays on the hub relay where port/
	// protocol is enforced. Inert when neither set is installed.
	if c.isRelayPinnedOrDeniedLocked(peer.AssignedIP) {
		c.mu.Unlock()
		return false
	}
	now := time.Now()
	switch peer.State {
	case P2PStateEstablished, P2PStateTrying:
		c.mu.Unlock()
		return true
	case P2PStateFailed:
		retryAt := c.retryAtLocked(peer)
		if now.Before(retryAt) {
			if gate := c.attemptGates[peer.ID]; gate != nil {
				gate.Store(retryAt.UnixNano())
			}
			c.mu.Unlock()
			return false
		}
	default:
		// A peer the peer list reset (it moved) right after a request
		// would get no answer inside the coordinator's window either.
		if window := peer.punchRequestedAt.Add(p2pCoordinatorWindow); now.Before(window) {
			if gate := c.attemptGates[peer.ID]; gate != nil {
				gate.Store(window.UnixNano())
			}
			c.mu.Unlock()
			return false
		}
	}
	peer.State = P2PStateTrying
	peer.LastUsed = now
	c.rebuildIndexesLocked()
	c.mu.Unlock()

	// Without a coordinator plan each side computes both sides' roles: the
	// peer's from the relay, which carries what this side last registered
	// and the address the coordinator last observed. If this side's view
	// has moved on (a new port mapping or interface) or a Register is still
	// unanswered, the two sides could both decide they are the easy one.
	// Register first and ask for the punch when the RegisterAck arrives.
	c.mu.RLock()
	awaitingAck := c.ackedSeq < c.registerSeq.Load()
	c.mu.RUnlock()
	changed := c.reregister.Load()
	if !changed && !awaitingAck {
		candidates, _, _ := c.announcedCandidates()
		c.mu.RLock()
		changed = !sameCandidateNetworks(candidates, c.registered)
		c.mu.RUnlock()
	}
	if changed || awaitingAck {
		c.mu.Lock()
		if !changed && c.ackedSeq >= c.registerSeq.Load() {
			// The RegisterAck arrived meanwhile.
			c.mu.Unlock()
			c.sendPunchRequest(peerID)
			return true
		}
		if c.pendingPunch == nil {
			c.pendingPunch = make(map[uint32]struct{})
		}
		c.pendingPunch[peerID] = struct{}{}
		unanswered := time.Since(c.registerAt)
		c.mu.Unlock()
		if changed || unanswered >= p2pRegisterAckWait {
			c.register()
		}
		return true
	}
	c.sendPunchRequest(peerID)
	return true
}

func (c *P2PClient) sendPunchRequest(peerID uint32) {
	c.mu.Lock()
	if peer := c.peers[peerID]; peer != nil {
		peer.punchRequestedAt = time.Now()
	}
	c.mu.Unlock()
	msg := &P2PMessage{
		Subtype:  P2PSubtypePunchRequest,
		TargetID: peerID,
	}
	copy(msg.PublicKey[:], c.myPublicKey[:])
	c.sendToServer(msg)
}

func (c *P2PClient) handlePunchRelay(msg *P2PMessage) {
	targetID := msg.TargetID
	now := time.Now()

	var relayedPubKey NoisePublicKey
	copy(relayedPubKey[:], msg.PublicKey[:])

	c.mu.Lock()
	if c.peers == nil {
		c.peers = make(map[uint32]*DiscoveredPeer)
	}
	if c.sessions == nil {
		c.sessions = make(map[uint32]*P2PSession)
	}
	if c.sessionByNonce == nil {
		c.sessionByNonce = make(map[[8]byte]*P2PSession)
	}
	if c.peerKeyIndex == nil {
		c.peerKeyIndex = make(map[NoisePublicKey]uint32)
	}
	if relayedPubKey.IsZero() && len(msg.Payload) == 0 && !isUsablePunchAddr(msg.ObservedAddr()) {
		// The coordinator's answer to a request whose target is offline,
		// unknown or not permitted a direct path. No punch happened, so it
		// costs the pair no attempt (spray budget, retry hold); it backs off
		// as before so a declining coordinator is not asked again at once.
		delete(c.pendingPunch, targetID)
		peer := c.peers[targetID]
		declined := peer != nil && peer.State == P2PStateTrying && c.sessions[targetID] == nil
		if declined {
			peer.State = P2PStateFailed
			peer.LastUsed = now
			peer.declines++
			// A decline opens no coordinator window.
			peer.punchRequestedAt = time.Time{}
			c.notePunchResultLocked(targetID, "unavailable (offline or not permitted)", now)
			c.setRetryGateLocked(peer)
			c.rebuildIndexesLocked()
		}
		c.mu.Unlock()
		if declined {
			c.logf("[P2P] Coordinator has no punch for target %d (offline or not permitted)", targetID)
		}
		return
	}
	if existing := c.peers[targetID]; !relayedPubKey.IsZero() &&
		(existing == nil || existing.PublicKey.IsZero() || existing.PublicKey.Equals(relayedPubKey)) {
		c.renumberPeerLocked(relayedPubKey, targetID)
	}
	peer, ok := c.peers[targetID]
	if !ok {
		peer = &DiscoveredPeer{ID: targetID, P2PCapable: true}
		c.peers[targetID] = peer
	}
	peer.LastSeen = now

	var teardown *p2pDirectTeardown
	if peer.State == P2PStateEstablished {
		// A relay racing the promotion it belongs to (both sides asked at
		// once) is noise. A later one means the peer lost the direct path
		// and is punching again: answering from a direct peer it no longer
		// reaches would leave both sides stuck, so return to the relay and
		// join the new attempt.
		if now.Sub(peer.EstablishedAt) < p2pEstablishedRelayGrace ||
			(!relayedPubKey.IsZero() && !peer.PublicKey.Equals(relayedPubKey)) {
			c.mu.Unlock()
			return
		}
		teardown = &p2pDirectTeardown{
			publicKey:  peer.PublicKey,
			assignedIP: append(net.IP(nil), peer.AssignedIP...),
			relayPeer:  peer.RelayPeer,
		}
		peer.Endpoint = nil
		peer.RelayPeer = nil
		peer.State = P2PStateTrying
		c.notePunchResultLocked(targetID, "peer punched again; direct path dropped", now)
	}

	if !relayedPubKey.IsZero() {
		if peer.PublicKey.IsZero() {
			peer.PublicKey = relayedPubKey
		} else if !peer.PublicKey.Equals(relayedPubKey) {
			peer.State = P2PStateFailed
			peer.LastUsed = now
			peer.PunchAttempts++
			c.setRetryGateLocked(peer)
			c.rebuildIndexesLocked()
			c.mu.Unlock()
			c.logErrf("[P2P] Punch relay key mismatch for target %d", targetID)
			return
		}
	}
	if peer.PublicKey.IsZero() {
		peer.State = P2PStateFailed
		peer.LastUsed = now
		peer.PunchAttempts++
		c.setRetryGateLocked(peer)
		c.rebuildIndexesLocked()
		c.mu.Unlock()
		c.logf("[P2P] Punch relay missing public key for target %d", targetID)
		return
	}
	if !c.serverPeerKey.IsZero() && peer.PublicKey.Equals(c.serverPeerKey) {
		peer.State = P2PStateFailed
		peer.LastUsed = now
		peer.PunchAttempts++
		c.setRetryGateLocked(peer)
		c.rebuildIndexesLocked()
		c.mu.Unlock()
		c.logErrf("[P2P] Refusing punch relay that targets the coordinator key")
		return
	}

	// When both sides request a punch at once the coordinator relays twice,
	// possibly with different nonces, and the two relays may arrive in either
	// order on each side. Keep the young session running and accept the
	// second nonce as well, so whichever nonce the peer settles on still
	// authenticates here.
	if current := c.sessions[targetID]; teardown == nil && current != nil &&
		now.Sub(current.createdAt) < p2pNonceGrace && current.TargetPubKey.Equals(peer.PublicKey) {
		if current.Nonce != msg.Nonce && !(current.hasAltNonce && current.altNonce == msg.Nonce) {
			if current.hasAltNonce {
				delete(c.sessionByNonce, current.altNonce)
			}
			current.altNonce = msg.Nonce
			current.hasAltNonce = true
			c.sessionByNonce[current.altNonce] = current
		}
		peer.LastUsed = now
		c.mu.Unlock()
		c.logf("[P2P] Punch relay for target %d joined the running attempt", targetID)
		return
	}

	if len(msg.Payload) >= net.IPv4len {
		assignedIP := append(net.IP(nil), msg.Payload[:net.IPv4len]...)
		if !assignedIP.Equal(net.IPv4zero) {
			peer.AssignedIP = assignedIP
		}
	}

	// Phase-3 residual #1 (inbound suspenders): the hub punch gate (facilitateDirect)
	// already refuses to relay a punch for a relay-pinned/denied pair, but enforce
	// it again here so the inbound promotion path can never build an all-ports
	// direct tunnel for a scoped/denied target even if the hub gate ever failed
	// open. Mirrors tryP2PByID's refusal; inert when neither set is installed.
	if c.isRelayPinnedOrDeniedLocked(peer.AssignedIP) {
		peer.State = P2PStateFailed
		peer.LastUsed = now
		peer.PunchAttempts++
		c.setRetryGateLocked(peer)
		c.rebuildIndexesLocked()
		c.mu.Unlock()
		c.logf("[P2P] Refusing inbound punch relay for relay-pinned/denied target %d", targetID)
		return
	}

	peer.LocalAddr = normalizeUDPAddr(msg.LocalAddr())
	peer.ObservedAddr = normalizeUDPAddr(msg.ObservedAddr())
	peer.CandidateAddrs = sanitizePunchTargets(DecodeP2PCandidatePayload(msg.Payload, net.IPv4len), peer.AssignedIP)
	peer.LastUsed = now
	peer.State = P2PStateTrying
	peer.declines = 0
	delete(c.pendingPunch, targetID)

	session := &P2PSession{
		TargetID:       targetID,
		TargetPubKey:   peer.PublicKey,
		LocalAddr:      peer.LocalAddr,
		ObservedAddr:   peer.ObservedAddr,
		CandidateAddrs: append([]net.UDPAddr(nil), peer.CandidateAddrs...),
		AssignedIP:     append(net.IP(nil), peer.AssignedIP...),
		createdAt:      now,
		done:           make(chan struct{}),
	}
	copy(session.Nonce[:], msg.Nonce[:])
	c.discardSessionLocked(targetID)
	c.sessions[targetID] = session
	c.sessionByNonce[session.Nonce] = session
	c.peerKeyIndex[peer.PublicKey] = targetID
	c.rebuildIndexesLocked()
	self := c.selfNATLocked()
	attempts := peer.PunchAttempts
	c.mu.Unlock()

	if teardown != nil {
		c.logf("[P2P] Peer %d is punching again; leaving the direct path for the relay", targetID)
		c.teardownDirect(*teardown)
	}

	plan := planPunch(session, self, attempts)
	ipv6 := 0
	for _, target := range plan.targets {
		if target.IP.To4() == nil {
			ipv6++
		}
	}
	c.logf("[P2P] Punch relay target=%d observed=%v local=%v candidates=%d targets=%d ipv6=%d nat=%s/%s spray=%d attempt=%d",
		targetID, session.ObservedAddr, session.LocalAddr, len(session.CandidateAddrs), len(plan.targets), ipv6,
		plan.self, plan.peer, len(plan.spray), attempts)

	job := p2pPunchJob{
		peerID:         targetID,
		session:        session,
		packet:         c.makeOuterPunchPacket(session),
		spray:          c.parsePunchTargets(plan.spray),
		sweeps:         plan.sweeps,
		reflexiveDelay: plan.reflexiveDelay,
	}
	job.targets, job.held, job.primaryCount = c.parsePlanTargets(plan)
	if len(job.packet) == 0 || len(job.targets) == 0 || !c.enqueuePunchJob(job) {
		// Nothing to punch (the coordinator knows no endpoint of the peer
		// yet, the startup race) or no room to: not a failed attempt.
		c.mu.Lock()
		ended := c.endPunchSessionIfCurrentLocked(peer, session, time.Now(), false)
		c.mu.Unlock()
		if ended {
			c.logf("[P2P] Punch relay for peer %d could not be scheduled", targetID)
		}
	}
}

// parsePlanTargets parses plan's targets, keeping its primary count and
// marking the public IPv4 ones held while plan delays reflexive sends.
func (c *P2PClient) parsePlanTargets(plan punchPlan) (endpoints []conn.Endpoint, held []bool, primary int) {
	endpoints = make([]conn.Endpoint, 0, len(plan.targets))
	for i, target := range plan.targets {
		endpoint, err := c.device.net.bind.ParseEndpoint(target.String())
		if err != nil {
			continue
		}
		if i < plan.primaryCount {
			primary++
		}
		endpoints = append(endpoints, endpoint)
		if plan.reflexiveDelay > 0 {
			held = append(held, p2pIsPublicIPv4(target))
		}
	}
	return endpoints, held, primary
}

// p2pDirectTeardown is what is needed to drop a direct WireGuard peer and
// hand its VPN address back to the relay, outside c.mu.
type p2pDirectTeardown struct {
	publicKey  NoisePublicKey
	assignedIP net.IP
	relayPeer  *Peer
}

func (c *P2PClient) teardownDirect(t p2pDirectTeardown) {
	if t.publicKey.IsZero() {
		return
	}
	c.device.RemovePeer(t.publicKey)
	relayPeer := t.relayPeer
	if relayPeer == nil {
		relayPeer = c.relayPeerForIP(t.assignedIP)
	}
	c.restoreRelayRoute(t.assignedIP, relayPeer)
}

// selfNATLocked classifies this device's own NAT from the coordinator's
// RegisterAck, using only what the coordinator keeps and relays to the peer
// (collectCoordinatorCandidateAddrs on the hub): an unspecified local
// address is dropped, and the candidates are the observed address followed
// by the usable registered ones. The peer then classifies this side the same
// way; a side it sees as unknown neither sprays nor holds back here. The
// hub's overlay-address rule needs nothing here: this device's tunnel
// interface is never a candidate (isSkippedCandidateInterface). c.mu must be
// held.
func (c *P2PClient) selfNATLocked() natClass {
	local := c.localAddr
	if !isUsablePunchAddr(local) {
		local = net.UDPAddr{}
	}
	candidates := make([]net.UDPAddr, 0, 1+len(c.registered))
	appendPunchCandidate(&candidates, c.observedAddr, nil)
	for _, candidate := range c.registered {
		appendPunchCandidate(&candidates, candidate, nil)
	}
	return classifyNAT(c.observedAddr, local, candidates)
}

func (c *P2PClient) parsePunchTargets(targets []net.UDPAddr) []conn.Endpoint {
	if len(targets) == 0 {
		return nil
	}
	endpoints := make([]conn.Endpoint, 0, len(targets))
	for _, target := range targets {
		endpoint, err := c.device.net.bind.ParseEndpoint(target.String())
		if err == nil {
			endpoints = append(endpoints, endpoint)
		}
	}
	return endpoints
}

func (c *P2PClient) enqueuePunchJob(job p2pPunchJob) bool {
	select {
	case <-c.ctx.Done():
		return false
	case c.punchQueue <- job:
		return true
	default:
		return false
	}
}

func (c *P2PClient) punchWorker() {
	for {
		select {
		case <-c.ctx.Done():
			return
		case job := <-c.punchQueue:
			c.holePunch(job)
		}
	}
}

func (c *P2PClient) holePunch(job p2pPunchJob) {
	start := time.Now()
	deadline := start.Add(p2pPunchTimeout)
	buffers := [][]byte{job.packet}
	primaryCount := min(job.primaryCount, len(job.targets))
	if primaryCount <= 0 {
		primaryCount = len(job.targets)
	}
	schedule := punchSchedule(job.reflexiveDelay)
	nextPrediction := start
	timer := time.NewTimer(0)
	defer timer.Stop()
	spray := newPunchSpray(len(job.spray), job.sweeps, start, &c.spraying)
	defer spray.release()
	var due []int
	send := func(target conn.Endpoint) bool {
		if !c.paceSend(job.session.done) {
			return false
		}
		_ = c.device.net.bind.Send(buffers, target)
		job.session.punchesSent.Add(1)
		return true
	}
	for round := 0; ; round++ {
		select {
		case <-c.ctx.Done():
			return
		case <-job.session.done:
			return
		case <-timer.C:
		}

		now := time.Now()
		if now.After(deadline) {
			c.mu.Lock()
			if job.session.Promoting {
				// Keep punching while the handshake is validated: the peer may
				// still need a punch to authenticate this side, and the open
				// NAT mapping carries the handshake. Validation always ends
				// (and stops this loop) before the extended deadline.
				deadline = job.session.promotedAt.Add(p2pHandshakeTimeout + time.Second)
				c.mu.Unlock()
				if now.After(deadline) {
					return
				}
			} else {
				peer := c.peers[job.peerID]
				failed := c.failPunchSessionIfCurrentLocked(peer, job.session, now)
				if failed {
					c.notePunchResultLocked(job.peerID, "punch timed out", now)
					c.logf("[P2P] Punch timeout for peer %d after %d targets — retry in ~%s",
						job.peerID, len(job.targets), c.retryAtLocked(peer).Sub(now).Round(time.Second))
				}
				c.mu.Unlock()
				if failed {
					c.reportPunchOutcome(job.peerID, job.session, punchOutcomeRelay, punchStageAttempted, netip.AddrPort{})
				}
				return
			}
		}
		// A UDP NAT mapping stays open for much longer than one punch round.
		// Refresh predicted ports at a slower pace while the observed endpoint
		// still gets every fast check. This avoids sending the same dozen
		// guesses on every round when a restrictive NAT drops them.
		elapsed := now.Sub(start)
		predict := primaryCount < len(job.targets) && !now.Before(nextPrediction) && elapsed >= job.reflexiveDelay
		if predict {
			nextPrediction = now.Add(p2pPredictionInterval)
		}
		due = punchRoundTargets(due[:0], round, elapsed, len(job.targets), primaryCount, predict, job.held, job.reflexiveDelay)
		for _, i := range due {
			if !send(job.targets[i]) {
				return
			}
		}
		if len(job.spray) > 0 {
			c.mu.RLock()
			promoted := job.session.Promoting
			c.mu.RUnlock()
			lo, hi := spray.step(time.Now(), promoted)
			if lo == 0 && hi > 0 {
				c.logf("[P2P] Spraying %d ports towards peer %d", len(job.spray), job.peerID)
			}
			for _, target := range job.spray[lo:hi] {
				if !send(target) {
					return
				}
			}
		}
		timer.Reset(time.Until(start.Add(punchRoundOffset(schedule, round+1))))
	}
}

// paceSend waits for the agent's send budget. It reports false when the
// client closed or the attempt ended meanwhile.
func (c *P2PClient) paceSend(done <-chan struct{}) bool {
	wait := c.sendBudget.reserve(time.Now())
	if wait <= 0 {
		return true
	}
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-c.ctx.Done():
		return false
	case <-done:
		return false
	case <-timer.C:
		return true
	}
}

// failPunchSessionIfCurrentLocked marks a punch attempt failed only when the
// timed-out session is still the active session for that peer. Punch attempts
// can overlap when both peers retry or the coordinator relays fresh endpoints;
// an older goroutine must not clobber a newer successful attempt.
func (c *P2PClient) failPunchSessionIfCurrentLocked(peer *DiscoveredPeer, session *P2PSession, now time.Time) bool {
	return c.endPunchSessionIfCurrentLocked(peer, session, now, true)
}

// endPunchSessionIfCurrentLocked ends session as failPunchSessionIfCurrentLocked
// does; attempted says whether a punch was actually tried, which counts as
// an attempt and holds the pair (see retryAtLocked).
func (c *P2PClient) endPunchSessionIfCurrentLocked(peer *DiscoveredPeer, session *P2PSession, now time.Time, attempted bool) bool {
	if peer == nil || session == nil || session.Established || peer.State == P2PStateEstablished {
		return false
	}
	current := c.sessions[peer.ID]
	if current != session {
		return false
	}
	peer.State = P2PStateFailed
	peer.LastUsed = now
	if attempted {
		peer.PunchAttempts++
		c.rememberFailureLocked(peer, session.ObservedAddr, now)
	}
	c.setRetryGateLocked(peer)
	c.forgetSessionLocked(peer.ID, session)
	session.signalDone()
	c.rebuildIndexesLocked()
	return true
}

// buildPunchTargets lists the addresses punched every round: IPv6 first (no
// NAT, at most a stateful firewall that both sides' simultaneous punches
// open), then IPv4 in the coordinator's order, which starts with the
// observed endpoint. With predict, ports next to public IPv4 targets are
// added for sequential allocators, up to p2pMaxPredictedTargets IPv4 targets.
func buildPunchTargets(session *P2PSession, predict bool) []net.UDPAddr {
	targets, _ := buildPunchTargetsWithPrimary(session, predict)
	return targets
}

func buildPunchTargetsWithPrimary(session *P2PSession, predict bool) ([]net.UDPAddr, int) {
	if session == nil {
		return nil, 0
	}
	all := make([]net.UDPAddr, 0, len(session.CandidateAddrs)+2)
	for _, candidate := range session.CandidateAddrs {
		appendPunchCandidate(&all, candidate, session.AssignedIP)
	}
	appendPunchCandidate(&all, session.ObservedAddr, session.AssignedIP)
	appendPunchCandidate(&all, session.LocalAddr, session.AssignedIP)

	targets := make([]net.UDPAddr, 0, len(all)+p2pMaxPredictedTargets)
	for _, addr := range all {
		if addr.IP.To4() == nil {
			targets = append(targets, addr)
		}
	}
	ipv6 := len(targets)
	for _, addr := range all {
		if addr.IP.To4() != nil {
			targets = append(targets, addr)
		}
	}
	primaryCount := len(targets)
	if !predict {
		return targets, primaryCount
	}
	limit := ipv6 + p2pMaxPredictedTargets
	baseLen := len(targets)
	for i := ipv6; i < baseLen && len(targets) < limit; i++ {
		appendPortPredictionCandidates(&targets, targets[i], session.AssignedIP, limit)
	}
	return targets, primaryCount
}

func sanitizePunchTargets(candidates []net.UDPAddr, assignedIP net.IP) []net.UDPAddr {
	out := make([]net.UDPAddr, 0, len(candidates))
	for _, candidate := range candidates {
		appendPunchCandidate(&out, candidate, assignedIP)
	}
	return out
}

func appendPunchCandidate(candidates *[]net.UDPAddr, candidate net.UDPAddr, assignedIP net.IP) {
	candidate = normalizeUDPAddr(candidate)
	if !isUsablePunchAddr(candidate) || isAssignedOverlayAddr(candidate, assignedIP) {
		return
	}
	key := candidate.String()
	for _, existing := range *candidates {
		if existing.String() == key {
			return
		}
	}
	*candidates = append(*candidates, candidate)
}

func appendPortPredictionCandidates(candidates *[]net.UDPAddr, base net.UDPAddr, assignedIP net.IP, limit int) {
	// IPv6 has no NAT, so there is no port to predict.
	if !p2pIsPublicIPv4(base) {
		return
	}
	for _, delta := range []int{1, -1, 2, -2, 3, -3, 5, -5, 8, -8, 13, -13} {
		if len(*candidates) >= limit {
			return
		}
		port := base.Port + delta
		if port <= 0 || port > 65535 {
			continue
		}
		appendPunchCandidate(candidates, net.UDPAddr{IP: base.IP, Port: port}, assignedIP)
	}
}

func isAssignedOverlayAddr(candidate net.UDPAddr, assignedIP net.IP) bool {
	if len(assignedIP) == 0 || assignedIP.Equal(net.IPv4zero) {
		return false
	}
	candidateIP := candidate.IP
	if ip4 := candidateIP.To4(); ip4 != nil {
		candidateIP = ip4
	}
	assigned := assignedIP
	if ip4 := assigned.To4(); ip4 != nil {
		assigned = ip4
	}
	return candidateIP.Equal(assigned)
}

func isPublicInternetPunchAddr(addr net.UDPAddr) bool {
	if !isUsablePunchAddr(addr) {
		return false
	}
	ip := addr.IP
	if ip4 := ip.To4(); ip4 != nil {
		ip = ip4
	}
	return ip.IsGlobalUnicast() && !ip.IsPrivate() && !ip.IsLoopback() && !ip.IsLinkLocalUnicast()
}

func p2pRetryDelay(attempts int) time.Duration {
	if attempts <= 0 {
		return p2pRetryBaseDelay
	}
	delay := p2pRetryBaseDelay << min(attempts, 3)
	if delay > p2pRetryMaxDelay {
		return p2pRetryMaxDelay
	}
	return delay
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}

func equalUDPAddr(a, b net.UDPAddr) bool {
	return a.Port == b.Port && a.IP.Equal(b.IP) && a.Zone == b.Zone
}

func (c *P2PClient) makePunchPacket(session *P2PSession) []byte {
	if session.TargetPubKey.IsZero() {
		return nil
	}

	packet := make([]byte, 1+8+32)
	packet[0] = P2PSubtypePunchPacket
	copy(packet[1:9], session.Nonce[:])

	c.device.staticIdentity.RLock()
	ss, err := c.device.staticIdentity.privateKey.sharedSecret(session.TargetPubKey)
	c.device.staticIdentity.RUnlock()
	if err != nil {
		return nil
	}

	mac, _ := blake2s.New256(ss[:])
	mac.Write(session.Nonce[:])
	sum := mac.Sum(nil)
	copy(packet[9:], sum)
	return packet
}

func (c *P2PClient) makeOuterPunchPacket(session *P2PSession) []byte {
	rawPacket := c.makePunchPacket(session)
	if len(rawPacket) == 0 {
		return nil
	}
	packet := make([]byte, 4+len(rawPacket))
	binary.LittleEndian.PutUint32(packet[:4], MessageP2PType)
	copy(packet[4:], rawPacket)
	return packet
}

func (c *P2PClient) verifyPunchPacket(packet []byte, session *P2PSession) bool {
	if len(packet) != 41 || packet[0] != P2PSubtypePunchPacket {
		return false
	}
	var nonce [8]byte
	copy(nonce[:], packet[1:9])
	if !session.acceptsNonce(nonce) {
		return false
	}
	return c.verifyPunchMAC(packet, session.TargetPubKey)
}

// verifyPunchMAC checks the punch MAC, keyed by the static-static shared
// secret, over the nonce the packet carries.
func (c *P2PClient) verifyPunchMAC(packet []byte, targetPubKey NoisePublicKey) bool {
	if len(packet) != 41 || packet[0] != P2PSubtypePunchPacket {
		return false
	}
	c.device.staticIdentity.RLock()
	ss, err := c.device.staticIdentity.privateKey.sharedSecret(targetPubKey)
	c.device.staticIdentity.RUnlock()
	if err != nil {
		return false
	}

	mac, _ := blake2s.New256(ss[:])
	mac.Write(packet[1:9])
	sum := mac.Sum(nil)
	return subtle.ConstantTimeCompare(sum, packet[9:]) == 1
}

func (c *P2PClient) GetEndpoint(peerID uint32) conn.Endpoint {
	c.mu.RLock()
	defer c.mu.RUnlock()
	if peer, ok := c.peers[peerID]; ok && peer.State == P2PStateEstablished {
		return peer.Endpoint
	}
	return nil
}

func (c *P2PClient) sendToServer(msg *P2PMessage) {
	if hook := c.phase2.toServer; hook != nil {
		hook(msg)
		return
	}
	c.mu.RLock()
	serverKey := c.serverPeerKey
	c.mu.RUnlock()
	if !serverKey.IsZero() {
		if serverPeer := c.device.LookupPeer(serverKey); serverPeer != nil {
			c.sendP2PMessage(serverPeer, msg)
			return
		}
	}

	c.device.peers.RLock()
	var serverPeer *Peer
	for _, peer := range c.device.peers.keyMap {
		peer.endpoint.Lock()
		hasEndpoint := peer.endpoint.val != nil
		peer.endpoint.Unlock()
		if hasEndpoint {
			serverPeer = peer
			break
		}
	}
	c.device.peers.RUnlock()

	if serverPeer == nil {
		return
	}

	c.mu.Lock()
	if c.serverPeerKey.IsZero() {
		c.serverPeerKey = serverPeer.handshake.remoteStatic
	}
	c.mu.Unlock()

	c.sendP2PMessage(serverPeer, msg)
}

func (c *P2PClient) isCoordinatorPeer(peer *Peer) bool {
	if peer == nil {
		return false
	}
	c.mu.RLock()
	serverKey := c.serverPeerKey
	c.mu.RUnlock()
	return !serverKey.IsZero() && serverKey.Equals(peer.handshake.remoteStatic)
}

func (c *P2PClient) sendP2PMessage(peer *Peer, msg *P2PMessage) {
	peer.SendP2PControl(msg.Encode())
}

func (c *P2PClient) HandlePunch(packet []byte, addr *net.UDPAddr) {
	if len(packet) != 41 || packet[0] != P2PSubtypePunchPacket || addr == nil {
		return
	}

	var nonce [8]byte
	copy(nonce[:], packet[1:9])

	c.mu.RLock()
	session := c.sessionByNonce[nonce]
	var peer *DiscoveredPeer
	var targetPubKey NoisePublicKey
	if session != nil && c.sessions[session.TargetID] == session && session.acceptsNonce(nonce) {
		peer = c.peers[session.TargetID]
		targetPubKey = session.TargetPubKey
	}
	c.mu.RUnlock()
	if session == nil || peer == nil {
		return
	}

	if !c.verifyPunchMAC(packet, targetPubKey) {
		return
	}

	endpoint, err := c.device.net.bind.ParseEndpoint(addr.String())
	if err != nil {
		return
	}

	now := time.Now()
	c.mu.Lock()
	peer = c.peers[session.TargetID]
	if peer == nil || c.sessions[session.TargetID] != session || peer.State == P2PStateEstablished {
		c.mu.Unlock()
		return
	}
	peer.LastUsed = now
	// Answer every authenticated punch, rate-limited: a single answer is
	// lost as easily as any punch, and the peer cannot authenticate this
	// side (and prepare its WireGuard peer) until one arrives.
	reply := now.Sub(session.lastReply) >= p2pPunchReplyInterval
	if reply {
		session.lastReply = now
	}
	startPromotion := !session.Promoting
	var job p2pPromotionJob
	if startPromotion {
		session.peerFacing = normalizeUDPAddr(*addr)
		// The punch loop keeps running until validation ends.
		session.Established = true // authenticated punch path is bidirectional
		session.Promoting = true
		session.promotedAt = now
		job = p2pPromotionJob{
			peerID:     peer.ID,
			session:    session,
			publicKey:  peer.PublicKey,
			assignedIP: append(net.IP(nil), peer.AssignedIP...),
			endpoint:   endpoint,
			startedAt:  now,
		}
	}
	c.mu.Unlock()

	if reply {
		outer := make([]byte, 4+len(packet))
		binary.LittleEndian.PutUint32(outer[:4], MessageP2PType)
		copy(outer[4:], packet)
		_ = c.device.net.bind.Send([][]byte{outer}, endpoint)
	}
	if !startPromotion {
		return
	}
	job.relayPeer = c.relayPeerForIP(job.assignedIP)

	c.logf("[P2P] Authenticated punch from %v (ID %d); validating WireGuard handshake", addr, job.peerID)
	if observed := session.ObservedAddr; addr.IP.Equal(observed.IP) && addr.Port != observed.Port {
		c.logf("[P2P] Peer %d maps per destination: the coordinator saw port %d, its punch came from %d",
			job.peerID, observed.Port, addr.Port)
	}
	if err := c.prepareDirectPeer(job.publicKey, job.assignedIP, endpoint.DstToString()); err != nil {
		c.failDirectPromotion(job, err)
		return
	}
	select {
	case <-c.ctx.Done():
		c.failDirectPromotion(job, c.ctx.Err())
	case c.promotionQueue <- job:
	default:
		c.failDirectPromotion(job, fmt.Errorf("promotion queue full"))
	}
}

// initiatesHandshake breaks the tie between two peers that authenticate each
// other at the same moment: only the side with the lower public key starts
// the WireGuard handshake, so the two initiations do not cross and replace
// each other's handshake state. The other side answers, and initiates only
// as a fallback after p2pResponderFallback.
func (c *P2PClient) initiatesHandshake(remote NoisePublicKey) bool {
	return bytes.Compare(c.myPublicKey[:], remote[:]) < 0
}

func (c *P2PClient) prepareDirectPeer(pubKey NoisePublicKey, assignedIP net.IP, endpointAddr string) error {
	if pubKey.IsZero() || assignedIP.To4() == nil || assignedIP.Equal(net.IPv4zero) {
		return fmt.Errorf("missing peer key or assigned IPv4 address")
	}
	c.mu.RLock()
	serverKey := c.serverPeerKey
	c.mu.RUnlock()
	if !serverKey.IsZero() && pubKey.Equals(serverKey) {
		return fmt.Errorf("direct peer key matches coordinator")
	}

	// Deliberately install no allowed_ip yet. Relay routing remains active
	// until promotionWorker observes a fresh authenticated WireGuard handshake.
	// Turning persistent keepalive on sends a keepalive at once, which starts
	// the handshake, so the waiting side leaves it off until later.
	initiate := c.initiatesHandshake(pubKey)
	conf := fmt.Sprintf("public_key=%x\nreplace_allowed_ips=true\nendpoint=%s\n", pubKey[:], endpointAddr)
	if initiate {
		conf += "persistent_keepalive_interval=25\n"
	}
	if err := c.device.IpcSet(conf); err != nil {
		return fmt.Errorf("configure direct candidate %s: %w", endpointAddr, err)
	}
	if wgPeer := c.device.LookupPeer(pubKey); wgPeer != nil {
		wgPeer.EnableRoaming()
		if initiate {
			wgPeer.SendKeepalive()
		}
	}
	return nil
}

// startDirectKeepalive turns persistent keepalive on for a direct candidate;
// if it was off this sends a keepalive, which initiates a handshake when no
// session exists yet.
func (c *P2PClient) startDirectKeepalive(pubKey NoisePublicKey) error {
	return c.device.IpcSet(fmt.Sprintf("public_key=%x\nupdate_only=true\npersistent_keepalive_interval=25\n", pubKey[:]))
}

func (c *P2PClient) promotionWorker() {
	for {
		select {
		case <-c.ctx.Done():
			return
		case job := <-c.promotionQueue:
			c.validateAndPromote(job)
		}
	}
}

func (c *P2PClient) validateAndPromote(job p2pPromotionJob) {
	timer := time.NewTimer(p2pHandshakeTimeout)
	defer timer.Stop()
	ticker := time.NewTicker(p2pHandshakePoll)
	defer ticker.Stop()
	initiate := c.initiatesHandshake(job.publicKey)
	fallbackAt := job.startedAt.Add(p2pResponderFallback)

	for {
		select {
		case <-c.ctx.Done():
			return
		case <-timer.C:
			c.failDirectPromotion(job, fmt.Errorf("direct handshake timeout"))
			return
		case <-ticker.C:
			wgPeer := c.device.LookupPeer(job.publicKey)
			if wgPeer == nil || wgPeer.lastHandshakeNano.Load() < job.startedAt.UnixNano() {
				if !initiate && wgPeer != nil && time.Now().After(fallbackAt) {
					// The peer's initiation never arrived (it may not have
					// authenticated us yet); initiate from this side.
					initiate = true
					c.logf("[P2P] No handshake from peer %d yet; initiating", job.peerID)
					if err := c.startDirectKeepalive(job.publicKey); err != nil {
						c.logf("[P2P] Direct keepalive for peer %d: %v", job.peerID, err)
					}
				}
				continue
			}

			// A newer relay may replace this session while the handshake is in
			// flight. Never let an obsolete promotion steal the /32 route.
			c.mu.RLock()
			peer := c.peers[job.peerID]
			current := peer != nil && peer.State == P2PStateTrying &&
				c.sessions[job.peerID] == job.session
			c.mu.RUnlock()
			if !current {
				c.dropOrphanCandidate(job)
				return
			}
			if err := c.activateDirectPeer(job.publicKey, job.assignedIP); err != nil {
				c.failDirectPromotion(job, err)
				return
			}

			now := time.Now()
			removeObsoleteCandidate := false
			c.mu.Lock()
			peer = c.peers[job.peerID]
			if peer != nil && peer.State == P2PStateTrying && c.sessions[job.peerID] == job.session {
				peer.State = P2PStateEstablished
				peer.Endpoint = job.endpoint
				peer.RelayPeer = job.relayPeer
				peer.EstablishedAt = now
				peer.quietAt = time.Time{}
				peer.LastUsed = now
				peer.PunchAttempts = 0
				peer.declines = 0
				delete(c.pairMemory, peer.PublicKey)
				c.noteDirectPeerLocked(peer.PublicKey, now)
				c.notePunchResultLocked(job.peerID, "direct", now)
				c.forgetSessionLocked(job.peerID, job.session)
				c.rebuildIndexesLocked()
			} else {
				removeObsoleteCandidate = true
			}
			c.mu.Unlock()
			job.session.signalDone()
			if removeObsoleteCandidate {
				c.device.RemovePeer(job.publicKey)
				c.restoreRelayRoute(job.assignedIP, job.relayPeer)
				return
			}
			c.reportPunchOutcome(job.peerID, job.session, punchOutcomeDirect, punchStagePromoted,
				endpointAddrPort(job.endpoint.DstToString()))
			c.logf(
				"[P2P] Direct path established with peer %d at %s in %s",
				job.peerID,
				job.endpoint.DstToString(),
				time.Since(job.startedAt).Round(time.Millisecond),
			)
			return
		}
	}
}

func (c *P2PClient) relayPeerForIP(ip net.IP) *Peer {
	c.mu.RLock()
	serverKey := c.serverPeerKey
	c.mu.RUnlock()
	if !serverKey.IsZero() {
		if serverPeer := c.device.LookupPeer(serverKey); serverPeer != nil {
			return serverPeer
		}
	}
	if ip4 := ip.To4(); ip4 != nil {
		return c.device.allowedips.Lookup(ip4)
	}
	return nil
}

func (c *P2PClient) restoreRelayRoute(ip net.IP, relayPeer *Peer) {
	ip4 := ip.To4()
	if relayPeer == nil || ip4 == nil || ip.Equal(net.IPv4zero) {
		return
	}
	key := relayPeer.handshake.remoteStatic
	if c.device.LookupPeer(key) != relayPeer {
		return
	}
	conf := fmt.Sprintf("public_key=%x\nallowed_ip=%s/32\n", key[:], ip4.String())
	if err := c.device.IpcSet(conf); err != nil {
		c.logErrf("[P2P] Failed to restore relay route for %s: %v", ip4, err)
	}
}

func (c *P2PClient) activateDirectPeer(pubKey NoisePublicKey, assignedIP net.IP) error {
	ip4 := assignedIP.To4()
	if ip4 == nil || assignedIP.Equal(net.IPv4zero) {
		return fmt.Errorf("cannot activate direct peer without assigned IPv4 address")
	}
	// Keepalive is on for both sides once the path is live (the waiting side
	// left it off during validation).
	conf := fmt.Sprintf("public_key=%x\nallowed_ip=%s/32\npersistent_keepalive_interval=25\n", pubKey[:], ip4.String())
	if err := c.device.IpcSet(conf); err != nil {
		return fmt.Errorf("activate direct route: %w", err)
	}

	if c.device.addPeerRouteHandler != nil {
		c.device.addPeerRouteHandler(ip4)
	}
	return nil
}

func (c *P2PClient) failDirectPromotion(job p2pPromotionJob, cause error) {
	removeCandidate := false
	c.mu.Lock()
	peer := c.peers[job.peerID]
	if peer != nil && c.sessions[job.peerID] == job.session && peer.State != P2PStateEstablished {
		now := time.Now()
		peer.State = P2PStateFailed
		peer.LastUsed = now
		peer.PunchAttempts++
		c.notePunchResultLocked(job.peerID, "handshake failed: "+cause.Error(), now)
		c.rememberFailureLocked(peer, job.session.ObservedAddr, now)
		c.setRetryGateLocked(peer)
		c.forgetSessionLocked(job.peerID, job.session)
		c.rebuildIndexesLocked()
		removeCandidate = true
	}
	c.mu.Unlock()
	job.session.signalDone()
	if removeCandidate {
		c.reportPunchOutcome(job.peerID, job.session, punchOutcomeRelay, punchStagePunchReceived, netip.AddrPort{})
	}
	if removeCandidate && !job.publicKey.IsZero() {
		c.device.RemovePeer(job.publicKey)
		c.restoreRelayRoute(job.assignedIP, job.relayPeer)
	} else {
		c.dropOrphanCandidate(job)
	}
	c.logf("[P2P] Direct path validation failed for peer %d; relay remains active: %v", job.peerID, cause)
}

// dropOrphanCandidate removes the WireGuard candidate a superseded promotion
// installed, unless a newer attempt or a live direct path now owns that peer.
// Left behind, it keeps sending handshakes to an endpoint that may be gone
// (a phone that left the Wi-Fi) for as long as the daemon runs.
func (c *P2PClient) dropOrphanCandidate(job p2pPromotionJob) {
	if job.publicKey.IsZero() {
		return
	}
	c.mu.RLock()
	peer := c.peers[job.peerID]
	owned := c.sessions[job.peerID] != nil || (peer != nil && peer.State == P2PStateEstablished)
	if !owned {
		if id, ok := c.peerKeyIndex[job.publicKey]; ok && id != job.peerID {
			other := c.peers[id]
			owned = c.sessions[id] != nil || (other != nil && other.State == P2PStateEstablished)
		}
	}
	c.mu.RUnlock()
	if owned {
		return
	}
	c.device.RemovePeer(job.publicKey)
	c.restoreRelayRoute(job.assignedIP, job.relayPeer)
}

// denyKeyForIP returns the raw big-endian address bytes of ip as a map key
// matching the receiver deny set's encoding (4 bytes for v4, 16 for v6), or ""
// if ip is empty.
func denyKeyForIP(ip net.IP) string {
	if ip4 := ip.To4(); ip4 != nil {
		return string(ip4)
	}
	if len(ip) == net.IPv6len {
		return string(ip)
	}
	return ""
}

// TearDownDeniedDirectPeers removes any live or in-flight direct peer whose
// overlay IP is in denied (keyed by raw address bytes, as the receiver deny set
// encodes them), restoring its relay route so a now-denied pair cannot keep
// using an already-established direct tunnel. In-flight promotions are aborted
// and the retry gate is set so the client does not immediately re-punch a pair
// the hub will refuse. Returns the overlay IPs torn down (for logging / exit
// cleanup by the caller). Reuses the existing RemovePeer + restoreRelayRoute
// primitive.
func (c *P2PClient) TearDownDeniedDirectPeers(denied map[string]struct{}) []net.IP {
	if len(denied) == 0 {
		return nil
	}
	type victim struct {
		pubKey NoisePublicKey
		ip     net.IP
		relay  *Peer
	}
	var victims []victim
	c.mu.Lock()
	serverKey := c.serverPeerKey
	for id, peer := range c.peers {
		if peer == nil || len(peer.AssignedIP) == 0 {
			continue
		}
		if peer.State != P2PStateEstablished && peer.State != P2PStateTrying {
			continue
		}
		if _, ok := denied[denyKeyForIP(peer.AssignedIP)]; !ok {
			continue
		}
		relay := peer.RelayPeer
		victims = append(victims, victim{
			pubKey: peer.PublicKey,
			ip:     append(net.IP(nil), peer.AssignedIP...),
			relay:  relay,
		})
		peer.State = P2PStateFailed
		peer.LastUsed = time.Now()
		c.setRetryGateLocked(peer)
		if session := c.sessions[id]; session != nil {
			c.forgetSessionLocked(id, session)
		}
	}
	c.rebuildIndexesLocked()
	c.mu.Unlock()

	var torn []net.IP
	for _, v := range victims {
		relay := v.relay
		if relay == nil && !serverKey.IsZero() {
			relay = c.device.LookupPeer(serverKey)
		}
		c.device.RemovePeer(v.pubKey)
		c.restoreRelayRoute(v.ip, relay)
		torn = append(torn, v.ip)
	}
	return torn
}

// isRelayPinnedOrDeniedLocked reports whether ip must never be given a direct
// tunnel: it is in the relay-pin set (scoped allow) or the receiver deny set
// (fully denied). c.mu must be held. Inert (false) when both sets are empty and
// for an empty/unknown ip. Shared by the outbound (tryP2PByID) and inbound
// (handlePunchRelay) promotion paths so they refuse symmetrically.
func (c *P2PClient) isRelayPinnedOrDeniedLocked(ip net.IP) bool {
	key := denyKeyForIP(ip)
	if key == "" {
		return false
	}
	if c.relayPinned != nil {
		if _, pinned := c.relayPinned[key]; pinned {
			return true
		}
	}
	return c.device.receiverDenyContains(key)
}

// ApplyRelayOnly installs the relay-pin set (replacing any previous one) and
// tears down any live direct tunnel to a pinned peer so its traffic falls back to
// the hub relay. The pin prevents re-promotion (see tryP2PByID). An empty set
// clears the pins — a pair that became direct-ok can be promoted again. Returns
// the overlay IPs whose direct tunnels were torn down.
func (c *P2PClient) ApplyRelayOnly(pins map[string]struct{}) []net.IP {
	c.mu.Lock()
	if len(pins) == 0 {
		c.relayPinned = nil
	} else {
		c.relayPinned = pins
	}
	c.mu.Unlock()
	if len(pins) == 0 {
		return nil
	}
	return c.TearDownDeniedDirectPeers(pins)
}

func (c *P2PClient) maintenanceLoop() {
	ticker := time.NewTicker(p2pMaintenanceInterval)
	defer ticker.Stop()
	lastTick := time.Now().Round(0)

	for {
		select {
		case <-c.ctx.Done():
			return
		case <-ticker.C:
		}
		tick := time.Now()
		c.maintenanceTick(lastTick, tick)
		lastTick = tick.Round(0)
	}
}

// maintenanceTick is one tick of the maintenance loop; lastTick is when the
// previous one ran.
func (c *P2PClient) maintenanceTick(lastTick, tick time.Time) {
	c.maintainEpoch(lastTick, tick)
	if c.defaultRouteChanged() {
		// Register from the new route this tick: the coordinator learns
		// the new observed address, and the RegisterAck or the changed
		// candidates start the epoch.
		c.logf("[P2P] Default route changed; registering again")
		c.reregister.Store(true)
	}
	c.mu.RLock()
	myID := c.myID
	c.mu.RUnlock()
	if c.registerDue(time.Now()) {
		c.register()
	}
	if myID == 0 {
		return
	}

	if c.peerListDue(time.Now()) {
		c.requestPeerList()
	}
	c.phase2Tick()

	now := time.Now()
	c.maintainPeers(now)
	c.prewarm(now)
	c.sweepTick(now)
	if dropped := c.droppedControl.Swap(0); dropped > 0 {
		c.logf("[P2P] Dropped %d control datagrams while the bounded queue was full", dropped)
	}
	if dropped := c.droppedAttempts.Swap(0); dropped > 0 {
		c.logf("[P2P] Coalesced %d direct-path attempts while the queue was full", dropped)
	}
}

// maintainPeers ends stalled attempts, keeps direct paths' NAT mappings
// open and returns direct paths that went quiet to the relay.
//
// A direct path whose last handshake is older than p2pDirectStaleAfter is
// dead (a NAT mapping expired, the peer moved or slept, this device slept).
// That is not a failed punch: the pair punched fine, so it goes back to
// discovered, not failed, and the idle sweep punches it again once the
// usual backoff has passed (sooner at an epoch start: a wake from sleep
// pre-warms it in the same tick). Marking it failed made the wake epoch's
// pre-warm refuse it, so recently direct peers stayed relayed after every
// sleep until traffic or the next epoch asked again.
func (c *P2PClient) maintainPeers(now time.Time) {
	var removeDirect []p2pDirectTeardown
	var keepalive []*Peer
	var quiet, resume []NoisePublicKey
	c.mu.Lock()
	indexesChanged := c.forgetUnlistedPeersLocked(now)
	for id, peer := range c.peers {
		switch peer.State {
		case P2PStateTrying:
			if now.Sub(peer.LastUsed) > p2pStalledAttemptTTL {
				peer.State = P2PStateFailed
				peer.LastUsed = now
				if c.sessions[id] == nil {
					// The coordinator never answered: back off like a
					// decline, no punch was tried.
					peer.declines++
					c.notePunchResultLocked(id, "no answer from the coordinator", now)
				} else {
					peer.PunchAttempts++
					c.notePunchResultLocked(id, "stalled", now)
				}
				delete(c.pendingPunch, id)
				c.setRetryGateLocked(peer)
				c.discardSessionLocked(id)
				indexesChanged = true
			}
		case P2PStateEstablished:
			wgPeer := c.device.LookupPeer(peer.PublicKey)
			lastHandshake := int64(0)
			if wgPeer != nil {
				lastHandshake = wgPeer.lastHandshakeNano.Load()
			}
			stale := lastHandshake == 0 || now.Sub(time.Unix(0, lastHandshake)) > p2pDirectStaleAfter
			switch c.idleTrimLocked(peer, wgPeer, !stale, now) {
			case p2pIdleQuiet:
				quiet = append(quiet, peer.PublicKey)
			case p2pIdleResume:
				resume = append(resume, peer.PublicKey)
			}
			if peer.quietAt.IsZero() {
				if wgPeer != nil && directKeepaliveDue(peer, wgPeer.txBytes.Load(), now) {
					keepalive = append(keepalive, wgPeer)
				}
				c.noteDirectPeerLocked(peer.PublicKey, now)
			}
			if stale && !peer.quietAt.IsZero() {
				// Idle and quiet on both sides (neither sent, so no
				// handshake since): close it; traffic punches again.
				c.logf("[P2P] Idle direct path to peer %d closed after %s without data; back to the relay",
					id, now.Sub(peer.quietAt.Add(-p2pDirectIdleTrim)).Round(time.Second))
				peer.State = P2PStateDiscovered
				peer.Endpoint = nil
				peer.EstablishedAt = time.Time{}
				peer.quietAt = time.Time{}
				peer.LastUsed = now
				c.idleTrimmed++
				delete(c.recentPeers, peer.PublicKey)
				c.notePunchResultLocked(id, "idle direct path closed", now)
				c.setRetryGateLocked(peer)
				removeDirect = append(removeDirect, p2pDirectTeardown{
					publicKey:  peer.PublicKey,
					assignedIP: append(net.IP(nil), peer.AssignedIP...),
					relayPeer:  peer.RelayPeer,
				})
				indexesChanged = true
			} else if stale {
				age := "never"
				if lastHandshake != 0 {
					age = now.Sub(time.Unix(0, lastHandshake)).Round(time.Second).String()
				}
				c.logf("[P2P] Direct path to peer %d went quiet (last handshake %s); back to the relay", id, age)
				peer.State = P2PStateDiscovered
				peer.Endpoint = nil
				peer.EstablishedAt = time.Time{}
				peer.LastUsed = now
				peer.PunchAttempts++
				c.staleDirect++
				c.notePunchResultLocked(id, "direct path went quiet", now)
				c.setRetryGateLocked(peer)
				c.sweepIdleLocked(id)
				removeDirect = append(removeDirect, p2pDirectTeardown{
					publicKey:  peer.PublicKey,
					assignedIP: append(net.IP(nil), peer.AssignedIP...),
					relayPeer:  peer.RelayPeer,
				})
				indexesChanged = true
			}
		}
	}
	if indexesChanged {
		c.rebuildIndexesLocked()
	}
	c.mu.Unlock()

	for _, stale := range removeDirect {
		c.teardownDirect(stale)
	}
	for _, wgPeer := range keepalive {
		wgPeer.SendKeepalive()
	}
	for _, key := range quiet {
		if err := c.device.IpcSet(fmt.Sprintf("public_key=%x\nupdate_only=true\npersistent_keepalive_interval=0\n", key[:])); err != nil {
			c.logErrf("[P2P] Stop keepalives on an idle direct path: %v", err)
		}
	}
	for _, key := range resume {
		if err := c.startDirectKeepalive(key); err != nil {
			c.logErrf("[P2P] Resume keepalives on a direct path: %v", err)
		}
	}
}

type p2pIdleAction int

const (
	p2pIdleNone p2pIdleAction = iota
	p2pIdleQuiet
	p2pIdleResume
)

// idleTrimLocked moves an established direct path into and out of the
// quiet state (p2pDirectIdleTrim): quiet once it carried no data for that
// long, back in use as soon as data flows again or it is exempt (the
// selected exit node, or the idle sweep runs). trim is false for a path
// that is already stale (after a sleep): that one is dead, not idle, and
// the stale teardown handles it as before (it stays a recent peer). Data counts both ways, so
// both sides of an idle path go quiet within a tick of each other, and a
// side that still sends brings the other back. c.mu must be held.
func (c *P2PClient) idleTrimLocked(peer *DiscoveredPeer, wgPeer *Peer, trim bool, now time.Time) p2pIdleAction {
	if wgPeer == nil {
		return p2pIdleNone
	}
	lastData := peer.EstablishedAt
	if d := wgPeer.lastDataNano.Load(); d != 0 {
		if at := time.Unix(0, d); at.After(lastData) {
			lastData = at
		}
	}
	exempt := c.sweepActive() || c.isPrewarmKeyLocked(peer.PublicKey)
	if !peer.quietAt.IsZero() {
		if exempt || lastData.After(peer.quietAt) {
			peer.quietAt = time.Time{}
			peer.lastTxAt = time.Time{}
			return p2pIdleResume
		}
		return p2pIdleNone
	}
	if !trim || exempt || lastData.IsZero() || now.Sub(lastData) < p2pDirectIdleTrim {
		return p2pIdleNone
	}
	peer.quietAt = now
	c.logf("[P2P] Direct path to peer %d idle for %s; keepalives off", peer.ID, now.Sub(lastData).Round(time.Second))
	return p2pIdleQuiet
}

// maintainEpoch starts a new network epoch when the device slept between
// two maintenance ticks or the epoch grew old. The wall clock, unlike the
// monotonic one, runs while the device sleeps.
func (c *P2PClient) maintainEpoch(lastTick, now time.Time) {
	slept := now.Round(0).Sub(lastTick.Round(0)) > p2pSleepGap
	c.mu.Lock()
	defer c.mu.Unlock()
	switch {
	case slept:
		c.requestEpochLocked(now, "woke from sleep")
		c.reregister.Store(true)
	case c.epochDeferred != "" && now.Sub(c.epochAt) >= p2pEpochMinGap:
		c.startEpochLocked(now, c.epochDeferred)
	case !c.epochAt.IsZero() && now.Sub(c.epochAt) >= p2pEpochMaxAge:
		c.startEpochLocked(now, "epoch age")
	}
}

// peerListDue reports whether the maintenance loop should poll the peer
// list: every p2pPeerListInterval (RegisterAcks poll too).
func (c *P2PClient) peerListDue(now time.Time) bool {
	return sinceWall(now, c.lastPeerList.Load()) >= c.peerListInterval()
}

// directKeepaliveDue reports whether this side has sent nothing on peer's
// direct path for p2pDirectKeepalive, given the WireGuard peer's tx counter.
// Each side sending on its own keeps its NAT mapping alive even when the
// other side's keepalives are the only traffic.
func directKeepaliveDue(peer *DiscoveredPeer, txBytes uint64, now time.Time) bool {
	if txBytes != peer.lastTxBytes || peer.lastTxAt.IsZero() {
		peer.lastTxBytes, peer.lastTxAt = txBytes, now
		return false
	}
	if now.Sub(peer.lastTxAt) < p2pDirectKeepalive {
		return false
	}
	peer.lastTxAt = now
	return true
}

func (c *P2PClient) discardSessionLocked(peerID uint32) {
	session := c.sessions[peerID]
	if session == nil {
		return
	}
	c.forgetSessionLocked(peerID, session)
	session.signalDone()
}

func (c *P2PClient) forgetSessionLocked(peerID uint32, session *P2PSession) {
	if c.sessions[peerID] == session {
		delete(c.sessions, peerID)
	}
	if c.sessionByNonce[session.Nonce] == session {
		delete(c.sessionByNonce, session.Nonce)
	}
	if session.hasAltNonce && c.sessionByNonce[session.altNonce] == session {
		delete(c.sessionByNonce, session.altNonce)
	}
}

func (c *P2PClient) GetEndpointForPeer(pk NoisePublicKey) conn.Endpoint {
	c.mu.RLock()
	defer c.mu.RUnlock()
	peerID, ok := c.peerKeyIndex[pk]
	if !ok {
		return nil
	}
	peer := c.peers[peerID]
	if peer != nil && peer.State == P2PStateEstablished {
		return peer.Endpoint
	}
	return nil
}

func (c *P2PClient) IsExitNode() bool {
	return false
}

func (c *P2PClient) GetDiscoveredPeers() []*DiscoveredPeer {
	c.mu.RLock()
	defer c.mu.RUnlock()
	out := make([]*DiscoveredPeer, 0, len(c.peers))
	for _, p := range c.peers {
		cp := *p
		cp.CandidateAddrs = append([]net.UDPAddr(nil), p.CandidateAddrs...)
		cp.AssignedIP = append(net.IP(nil), p.AssignedIP...)
		out = append(out, &cp)
	}
	return out
}
