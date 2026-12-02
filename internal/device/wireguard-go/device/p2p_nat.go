package device

import (
	"math"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

// natClass is what the coordinator's reflection says about the NAT in front
// of an endpoint. The coordinator is the only reflector, so mapping behaviour
// is inferred rather than measured: a NAT that kept the WireGuard port
// (Linux-style masquerade, most home routers) reuses one mapping for every
// destination in practice. One that rewrote it (carrier-grade NAT on mobile
// and much broadband, e.g. China Unicom/Mobile/Telecom) may allocate a new
// port per destination: endpoint-dependent mapping, "symmetric", NAT type 4.
type natClass uint8

const (
	natClassUnknown    natClass = iota
	natClassPublic              // the observed address is on the device itself
	natClassMapped              // a router port mapping (NAT-PMP/UPnP) is announced
	natClassPreserving          // the NAT kept the WireGuard port
	natClassRewriting           // the NAT rewrote the port; mapping may be endpoint-dependent
)

func (n natClass) String() string {
	switch n {
	case natClassPublic:
		return "public"
	case natClassMapped:
		return "port-mapped"
	case natClassPreserving:
		return "port-preserving"
	case natClassRewriting:
		return "port-rewriting"
	default:
		return "unknown"
	}
}

// easy reports whether the endpoint the coordinator saw is the one this side
// uses towards any peer, so a peer can aim at it directly.
func (n natClass) easy() bool {
	return n == natClassPublic || n == natClassMapped || n == natClassPreserving
}

// stableSource reports whether every packet this side sends leaves from the
// same public endpoint, so sending to many destinations costs no NAT ports.
// Only such a side may spray: a spray from behind an endpoint-dependent NAT
// would allocate one carrier port per packet and could exhaust its block.
func (n natClass) stableSource() bool {
	return n == natClassPublic || n == natClassPreserving
}

const (
	// p2pSprayFirstPorts and p2pSprayPorts bound the spray of an easy side
	// towards a port-rewriting peer: the first attempt guesses a sequential
	// allocator (mostly above the peer's observed port), later attempts a
	// port block centred on it.
	p2pSprayFirstPorts = 128
	p2pSprayPorts      = 256
	// p2pSprayPreservingPorts caps the spray of a port-preserving side. One
	// reflector cannot tell endpoint-independent mapping from a NAT that
	// preserved the port on one flow only; such a NAT would spend a carrier
	// mapping on every sprayed destination.
	p2pSprayPreservingPorts = 32
	// p2pSprayMaxAttempts stops spraying after this many failed attempts
	// until the peer's address changes (which resets the attempt count).
	p2pSprayMaxAttempts = 2
	// p2pSprayDelay is when the spray starts. The easy side speaks first:
	// its spray opens its own filter before the hard side's first send.
	p2pSprayDelay time.Duration = 0
	// p2pHardSideDelay holds a port-rewriting side's first send to an easy
	// peer's public endpoint, so the easy side's first packets (and spray)
	// are out before the hard side's NAT picks its port towards it.
	p2pHardSideDelay = 400 * time.Millisecond
	// p2pSprayInterval separates sweeps; filter entries opened by a sweep
	// outlive it (UDP conntrack keeps unreplied entries ~30s).
	p2pSprayInterval = 6 * time.Second
	p2pSpraySweeps   = 2
	// p2pSprayPerRound paces a sweep over several punch rounds
	// (at most ~700 packets/s at the fastest round interval).
	p2pSprayPerRound = 32
	// Predicted ports keep their NAT filter state after one check; repeating
	// them each fast punch round wastes network and socket work.
	p2pPredictionInterval = 2 * time.Second
	// p2pSprayMinPort excludes ports carrier NATs do not allocate.
	p2pSprayMinPort = 1024

	// p2pDirectKeepalive is the longest a direct path may go without this
	// side sending. Carrier NATs commonly drop idle UDP mappings after
	// 30s or less, and many refresh a mapping only on outbound packets.
	// WireGuard's persistent keepalive is reset by received packets, so on
	// an idle path only one side keeps transmitting; this keeps both sides'
	// mappings alive.
	p2pDirectKeepalive = 12 * time.Second
)

// p2pIsPublicIPv4 decides whether an address is a public IPv4 endpoint;
// tests substitute loopback.
var p2pIsPublicIPv4 = isPublicIPv4PunchAddr

func isPublicIPv4PunchAddr(addr net.UDPAddr) bool {
	return addr.IP.To4() != nil && isPublicInternetPunchAddr(addr)
}

// classifyNAT infers the NAT in front of an endpoint from the coordinator's
// observation, the endpoint's reported default-route address (which carries
// its WireGuard listen port) and its other candidates.
func classifyNAT(observed, local net.UDPAddr, candidates []net.UDPAddr) natClass {
	observed = normalizeUDPAddr(observed)
	if !p2pIsPublicIPv4(observed) {
		return natClassUnknown
	}
	local = normalizeUDPAddr(local)
	if local.IP.Equal(observed.IP) && local.Port == observed.Port {
		return natClassPublic
	}
	listenPort := local.Port
	for _, candidate := range candidates {
		candidate = normalizeUDPAddr(candidate)
		if candidate.Port <= 0 || (candidate.IP.Equal(observed.IP) && candidate.Port == observed.Port) {
			continue
		}
		if p2pIsPublicIPv4(candidate) {
			// A second public endpoint is a router port mapping (or a
			// public interface address): reachable without punching.
			return natClassMapped
		}
		if listenPort <= 0 {
			// Interface candidates (LAN, IPv6) carry the listen port.
			listenPort = candidate.Port
		}
	}
	switch {
	case listenPort <= 0:
		return natClassUnknown
	case observed.Port == listenPort:
		return natClassPreserving
	default:
		return natClassRewriting
	}
}

// punchPlan is how one side punches towards a peer.
type punchPlan struct {
	self, peer natClass
	// targets are punched every round. The first p2pFirstRoundTargets
	// primary targets are the only ones sent in the first rounds.
	targets []net.UDPAddr
	// primaryCount separates observed/host addresses from predicted ports,
	// which need only occasional refreshes after their NAT filter opens.
	primaryCount int
	// spray is swept a few times, paced, after p2pSprayDelay.
	spray  []net.UDPAddr
	sweeps int
	// reflexiveDelay holds back sends to the peer's public IPv4 addresses
	// (the hard side of an easy↔hard pair); LAN and IPv6 go at once.
	reflexiveDelay time.Duration
}

// planPunch picks the punch strategy for session. Without a coordinator plan
// both sides derive the same roles from the same data: this side from what
// it last registered plus the latest RegisterAck, the peer from the relay.
//   - Towards a mapped or public peer this side sends at once, whatever its
//     own class: a port forward or public address accepts anyone.
//   - Easy↔hard: the easy side starts at once and, when its own source is
//     stable, sprays a bounded window of ports around the hard peer's
//     observed port from the start. That opens its own NAT's filter for the
//     port the peer's NAT will pick towards it. The hard side sends to the
//     easy side's public endpoint p2pHardSideDelay later, so its packets
//     arrive through an open filter and are answered at their real source.
//   - Easy↔easy and hard↔hard: both start at once.
//
// A mapped side never sprays (see stableSource).
func planPunch(session *P2PSession, self natClass, attempts int) punchPlan {
	plan := punchPlan{
		self: self,
		peer: classifyNAT(session.ObservedAddr, session.LocalAddr, session.CandidateAddrs),
	}
	if self == natClassRewriting && plan.peer == natClassPreserving {
		plan.reflexiveDelay = p2pHardSideDelay
	}
	spray := plan.peer == natClassRewriting && self.stableSource() && attempts < p2pSprayMaxAttempts
	// Small port predictions are kept for peers of unknown behaviour; they
	// are pointless towards an easy peer and the spray covers them.
	plan.targets, plan.primaryCount = buildPunchTargetsWithPrimary(session, !plan.peer.easy() && !spray)
	prioritizeFirstRoundTargets(plan.targets[:plan.primaryCount], session.ObservedAddr)
	if spray {
		n, back := p2pSprayFirstPorts, p2pSprayFirstPorts/4
		if attempts > 0 {
			n, back = p2pSprayPorts, p2pSprayPorts/2
		}
		if self == natClassPreserving {
			n, back = p2pSprayPreservingPorts, p2pSprayPreservingPorts*back/n
		}
		plan.spray = sprayPorts(session.ObservedAddr, n, back, plan.targets)
		if len(plan.spray) > 0 {
			plan.sweeps = p2pSpraySweeps
		}
	}
	return plan
}

// prioritizeFirstRoundTargets moves one target of each kind to the front, in
// their existing order: the first IPv6 address, a LAN address, a mapped
// public address and the observed one. The first rounds send only
// p2pFirstRoundTargets targets, so a host with many interface candidates
// must not crowd out its reflexive endpoint.
func prioritizeFirstRoundTargets(targets []net.UDPAddr, observed net.UDPAddr) {
	if len(targets) <= p2pFirstRoundTargets {
		return
	}
	observed = normalizeUDPAddr(observed)
	const (
		kindIPv6 = iota
		kindLAN
		kindMapped
		kindObserved
		kinds
	)
	var seen [kinds]bool
	picked := make([]bool, len(targets))
	for i, target := range targets {
		kind := kindLAN
		switch {
		case target.IP.To4() == nil:
			kind = kindIPv6
		case target.IP.Equal(observed.IP) && target.Port == observed.Port:
			kind = kindObserved
		case p2pIsPublicIPv4(target):
			kind = kindMapped
		}
		if !seen[kind] {
			seen[kind], picked[i] = true, true
		}
	}
	ordered := make([]net.UDPAddr, 0, len(targets))
	for pass := 0; pass < 2; pass++ {
		for i, target := range targets {
			if picked[i] == (pass == 0) {
				ordered = append(ordered, target)
			}
		}
	}
	copy(targets, ordered)
}

// The Rung 4 round schedule: dense while an endpoint-independent pair
// connects within one round trip, then once a second to the deadline.
const (
	// p2pFirstRounds rounds send only p2pFirstRoundTargets targets.
	p2pFirstRounds       = 5
	p2pFirstRoundTargets = 5
	p2pLateRoundInterval = time.Second
)

var p2pPunchOffsets = [...]time.Duration{
	0, 50 * time.Millisecond, 100 * time.Millisecond, 150 * time.Millisecond, 200 * time.Millisecond,
	300 * time.Millisecond, 450 * time.Millisecond, 700 * time.Millisecond,
	time.Second, 1500 * time.Millisecond, 2 * time.Second,
}

// punchSchedule lists when, from the start of an attempt, each round is
// sent. A held-back reflexive send gets its own round at delay.
func punchSchedule(delay time.Duration) []time.Duration {
	schedule := make([]time.Duration, 0, len(p2pPunchOffsets)+1)
	for _, offset := range p2pPunchOffsets {
		if delay > 0 && delay < offset && (len(schedule) == 0 || schedule[len(schedule)-1] < delay) {
			schedule = append(schedule, delay)
		}
		schedule = append(schedule, offset)
	}
	return schedule
}

// punchRoundOffset is when round is sent; after the table, rounds follow
// every p2pLateRoundInterval until the attempt ends.
func punchRoundOffset(schedule []time.Duration, round int) time.Duration {
	if round < len(schedule) {
		return schedule[round]
	}
	last := schedule[len(schedule)-1]
	return last + time.Duration(round-len(schedule)+1)*p2pLateRoundInterval
}

// punchRoundTargets lists the indexes of targets sent in round at elapsed:
// the primary targets (only the first p2pFirstRoundTargets during the first
// rounds), then the predicted ones when predict is set. Targets marked held
// wait until delay.
func punchRoundTargets(dst []int, round int, elapsed time.Duration, total, primary int, predict bool, held []bool, delay time.Duration) []int {
	limit := primary
	if round < p2pFirstRounds {
		limit = min(limit, p2pFirstRoundTargets)
	}
	add := func(i int) {
		if elapsed < delay && i < len(held) && held[i] {
			return
		}
		dst = append(dst, i)
	}
	for i := 0; i < limit; i++ {
		add(i)
	}
	if predict {
		for i := primary; i < total; i++ {
			add(i)
		}
	}
	return dst
}

// p2pSendRate and p2pSendBurst bound every punch and spray packet this agent
// sends, all peers combined (RFC 8445 §14.2 paces checks per agent).
const (
	p2pSendRate  = 100
	p2pSendBurst = 20
)

// p2pSendBucket is the agent's token bucket for punch and spray sends. The
// zero value is full.
type p2pSendBucket struct {
	mu     sync.Mutex
	tokens float64
	last   time.Time
}

// reserve takes one token at now and returns how long the caller must wait
// before sending. Tokens go negative so concurrent attempts queue fairly.
func (b *p2pSendBucket) reserve(now time.Time) time.Duration {
	b.mu.Lock()
	defer b.mu.Unlock()
	switch {
	case b.last.IsZero():
		b.tokens = p2pSendBurst
		b.last = now
	case now.After(b.last):
		b.tokens = math.Min(p2pSendBurst, b.tokens+now.Sub(b.last).Seconds()*p2pSendRate)
		b.last = now
	}
	b.tokens--
	if b.tokens >= 0 {
		return 0
	}
	return time.Duration(-b.tokens / p2pSendRate * float64(time.Second))
}

// sprayPorts lists up to n ports on base's IP near base's port, nearest
// first, at most back of them below it, skipping exclude.
func sprayPorts(base net.UDPAddr, n, back int, exclude []net.UDPAddr) []net.UDPAddr {
	base = normalizeUDPAddr(base)
	skip := make(map[int]struct{}, len(exclude)+1)
	skip[base.Port] = struct{}{}
	for _, addr := range exclude {
		if addr.IP.Equal(base.IP) {
			skip[addr.Port] = struct{}{}
		}
	}
	out := make([]net.UDPAddr, 0, n)
	add := func(port int) {
		if port < p2pSprayMinPort || port > 65535 || len(out) >= n {
			return
		}
		if _, ok := skip[port]; ok {
			return
		}
		skip[port] = struct{}{}
		out = append(out, net.UDPAddr{IP: base.IP, Port: port})
	}
	below := 0
	for d := 1; len(out) < n && d <= 65535; d++ {
		add(base.Port + d)
		if below < back && base.Port-d >= p2pSprayMinPort {
			before := len(out)
			add(base.Port - d)
			below += len(out) - before
		}
	}
	return out
}

// punchSpray paces a plan's spray across punch rounds. One spray runs at a
// time per client (limiter) so several peers never multiply the rate.
type punchSpray struct {
	size    int
	sweeps  int
	next    int
	nextAt  time.Time
	active  bool
	limiter *atomic.Bool
}

func newPunchSpray(size, sweeps int, start time.Time, limiter *atomic.Bool) *punchSpray {
	if size == 0 {
		sweeps = 0
	}
	return &punchSpray{size: size, sweeps: sweeps, nextAt: start.Add(p2pSprayDelay), limiter: limiter}
}

// step returns the spray indexes [lo, hi) to send this round. promoted stops
// any further sweeps: the peer already answered.
func (s *punchSpray) step(now time.Time, promoted bool) (lo, hi int) {
	if s == nil || s.sweeps <= 0 {
		return 0, 0
	}
	if promoted {
		s.sweeps = 0
		s.release()
		return 0, 0
	}
	if !s.active {
		if now.Before(s.nextAt) || !s.limiter.CompareAndSwap(false, true) {
			return 0, 0
		}
		s.active, s.next = true, 0
	}
	lo = s.next
	hi = min(lo+p2pSprayPerRound, s.size)
	s.next = hi
	if hi == s.size {
		s.sweeps--
		s.nextAt = now.Add(p2pSprayInterval)
		s.release()
	}
	return lo, hi
}

func (s *punchSpray) release() {
	if s != nil && s.active {
		s.active = false
		s.limiter.Store(false)
	}
}
