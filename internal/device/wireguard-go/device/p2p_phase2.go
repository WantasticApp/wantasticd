package device

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"sync"
	"time"
)

// Phase 2 of the traversal design (§8): once per network epoch this side
// classifies its NAT against the balancer and the hub's observer and sends
// the result to the hub (NatReport, subtype 9), and it reports how each punch
// ended (PunchOutcome, 12). A hub without Phase 2 never answers the first
// NatReport with HubCaps (10); until a HubCaps arrives this side sends no
// STUN, no probe request and no outcome, so against today's hub it behaves
// exactly as before apart from one small NatReport per epoch. None of this
// changes punching: roles stay the legacy ones (Rung 4) until PunchPlan.

const (
	// p2pPhase2Caps are what this client handles: PunchDecline and the
	// outcome funnel. Not plan (Phase 3).
	p2pPhase2Caps = p2pCapDecline | p2pCapOutcome
	// p2pClassifyGatedRetry re-checks an epoch whose classification was
	// skipped because the observers would not leave on the physical path
	// (exit node) or the hub link was on TCP.
	p2pClassifyGatedRetry = 2 * time.Minute
	p2pPathTypeNone       = 0xff
)

// Path types of PunchOutcome (§5).
const (
	p2pPathLAN uint8 = iota
	p2pPathIPv6
	p2pPathReflexive
	p2pPathPredicted
)

type p2pPhase2 struct {
	stun p2pSTUN

	mu sync.Mutex
	// caps is the hub's last HubCaps; nil means the hub never answered (an
	// old hub) and every Phase 2 behaviour stays off.
	caps *hubCaps
	// queriedEpoch is the epoch whose caps query went out; reportedEpoch
	// the epoch whose classification went out (0: none).
	queriedEpoch  uint64
	reportedEpoch uint64
	classifying   bool
	// gatedAt is when the reported epoch's classification was skipped
	// (zero: it ran).
	gatedAt time.Time
	// self is the last classification sent, and report the NatReport that
	// carried it (resent as is when the coordinator lost it).
	self   natResult
	selfOK bool
	report natReport
	seq    uint64
	// resync is set when the coordinator renumbered peers (it restarted):
	// the next RegisterAck sends this epoch's report again.
	resync bool
	// bypass, when set, makes sure the observers' addresses leave on the
	// physical path (the exit node's bypass routes) and reports whether
	// they do.
	bypass func(addrs []netip.Addr) bool
	// env and obsA replace the network, toServer the coordinator, in tests.
	env      natProbeEnv
	obsA     netip.AddrPort
	toServer func(*P2PMessage)
}

// SetObserverBypass installs the exit node's check for the observer
// addresses (§2.0): it must pin them to the physical path, as for the hub,
// and report whether that is in place. Classification is skipped, and the
// class reported unknown, while it reports false.
func (c *P2PClient) SetObserverBypass(ready func(addrs []netip.Addr) bool) {
	c.phase2.mu.Lock()
	c.phase2.bypass = ready
	c.phase2.mu.Unlock()
}

// ObserverAddrs are the hub's observer addresses from HubCaps, for the exit
// node's bypass set. Empty until a Phase 2 hub answered.
func (c *P2PClient) ObserverAddrs() []netip.Addr {
	c.phase2.mu.Lock()
	defer c.phase2.mu.Unlock()
	if c.phase2.caps == nil {
		return nil
	}
	seen := map[netip.Addr]bool{}
	var out []netip.Addr
	for _, o := range c.phase2.caps.Observers {
		if a := o.Addr().Unmap(); a.IsValid() && !seen[a] {
			seen[a] = true
			out = append(out, a)
		}
	}
	return out
}

// stunBind is the bind's STUN hook, when it has one.
func (c *P2PClient) stunBind() P2PSTUNBind {
	if c.device == nil {
		return nil
	}
	b, _ := c.device.net.bind.(P2PSTUNBind)
	return b
}

func (c *P2PClient) startPhase2() {
	if b := c.stunBind(); b != nil {
		b.SetP2PSTUNHandler(c.phase2.stun.handle)
	}
}

func (c *P2PClient) stopPhase2() {
	if b := c.stunBind(); b != nil {
		b.SetP2PSTUNHandler(nil)
	}
}

// phase2Tick runs from the maintenance loop and after RegisterAck and
// HubCaps: once the coordinator knows this side's address in an epoch, ask
// a hub that has not answered yet for HubCaps, or classify for a hub that
// has.
func (c *P2PClient) phase2Tick() {
	c.mu.RLock()
	myID, epoch, observed := c.myID, c.epoch, c.observedAddr
	c.mu.RUnlock()
	if myID == 0 || epoch == 0 || !isUsablePunchAddr(observed) {
		return
	}
	p := &c.phase2
	p.mu.Lock()
	switch {
	case p.classifying:
		p.mu.Unlock()
	case p.caps == nil:
		if p.queriedEpoch == epoch {
			p.mu.Unlock()
			return
		}
		p.queriedEpoch = epoch
		p.mu.Unlock()
		c.sendNatReport(natReport{Caps: p2pPhase2Caps, Class: natV2Unknown, Filter: natFilterUnknown,
			Epoch: uint32(epoch), Flags: natFlagCapsQuery})
	case p.reportedEpoch != epoch || (!p.gatedAt.IsZero() && time.Since(p.gatedAt) >= p2pClassifyGatedRetry):
		p.classifying = true
		p.mu.Unlock()
		c.startWorker(func() { c.classifyEpoch(epoch) })
	default:
		p.mu.Unlock()
	}
}

// classifyEpoch classifies this side's NAT for epoch and reports it. A
// result from an epoch that ended meanwhile is dropped; the next tick
// classifies the new one.
func (c *P2PClient) classifyEpoch(epoch uint64) {
	p := &c.phase2
	var res natResult
	gated := false
	var flags uint16
	defer func() {
		p.mu.Lock()
		p.classifying = false
		p.mu.Unlock()
	}()
	p.mu.Lock()
	retry := p.reportedEpoch == epoch
	p.mu.Unlock()

	in, env, reason := c.natInputs()
	if reason != "" && retry {
		// Still gated: the hub already has this epoch's "unknown".
		p.mu.Lock()
		p.gatedAt = time.Now()
		p.mu.Unlock()
		return
	}
	if reason != "" {
		gated = true
		if reason == "tcp" {
			flags |= natFlagOnTCP
		}
		res = natResult{class: natV2Unknown, filter: natFilterUnknown}
		c.logf("[P2P] NAT classification skipped this epoch: %s", reason)
	} else {
		res = classifyNATv2(c.ctx, env, in)
	}
	if c.ctx.Err() != nil {
		return
	}
	c.mu.RLock()
	current := c.epoch == epoch
	v6 := false
	for _, candidate := range c.registered {
		if candidate.IP.To4() == nil && isPublicInternetPunchAddr(candidate) {
			v6 = true
		}
	}
	c.mu.RUnlock()
	if !current {
		return
	}
	if v6 {
		flags |= natFlagV6Global
	}
	p.mu.Lock()
	p.reportedEpoch = epoch
	p.gatedAt = time.Time{}
	if gated {
		p.gatedAt = time.Now()
	}
	p.self, p.selfOK = res, !gated
	report := natReport{
		Caps: p2pPhase2Caps, Class: res.class, Confidence: res.confidence, Filter: res.filter,
		ObsA: res.obsA, ObsB: res.obsB, Stride: res.stride, Lambda: res.lambda,
		WinLo: res.winLo, WinHi: res.winHi, Epoch: uint32(epoch), Flags: flags,
	}
	p.report = report
	p.mu.Unlock()
	c.logf("[P2P] NAT class %s filter %s (A=%v B=%v samples=%v) for epoch %d",
		natClassName(res.class), natFilterName(res.filter), res.obsA, res.obsB, res.samples, epoch)
	c.sendNatReport(report)
}

// phase2Resync runs before phase2Tick on a RegisterAck after the coordinator
// restarted (it renumbered this device, or peers, earlier). The hub keeps
// Phase 2 state in memory only, so it no longer knows this epoch's report:
// send the same report again, without classifying again (a fleet that
// reclassified after every deploy would herd the observer), or, if the hub
// never answered, let phase2Tick ask it for HubCaps once more.
func (c *P2PClient) phase2Resync(restarted bool) {
	c.mu.RLock()
	epoch := c.epoch
	c.mu.RUnlock()
	p := &c.phase2
	p.mu.Lock()
	restarted = restarted || p.resync
	p.resync = false
	if !restarted {
		p.mu.Unlock()
		return
	}
	if p.caps == nil {
		p.queriedEpoch = 0
		p.mu.Unlock()
		return
	}
	resend := !p.classifying && p.reportedEpoch == epoch && p.report.Epoch == uint32(epoch)
	report := p.report
	p.mu.Unlock()
	if resend {
		c.logf("[P2P] Coordinator restarted; sending the NAT report for epoch %d again", epoch)
		c.sendNatReport(report)
	}
}

// natInputs gathers what a classification needs, or the reason it must be
// skipped: no STUN hook in the bind, the hub link on TCP (STUN to the
// balancer would ride the TLS bridge), or observers that would not leave on
// the same physical path as the balancer (an exit node without their bypass
// routes, where observer B would see the exit's NAT).
func (c *P2PClient) natInputs() (natInputs, natProbeEnv, string) {
	p := &c.phase2
	p.mu.Lock()
	caps, bypass, env, obsA := p.caps, p.bypass, p.env, p.obsA
	p.mu.Unlock()
	var in natInputs
	if caps != nil {
		in.observers = append(in.observers, caps.Observers...)
	}
	in.obsA = obsA
	if !in.obsA.IsValid() {
		in.obsA = c.coordinatorEndpoint()
	}
	c.mu.RLock()
	if local, ok := netip.AddrFromSlice(c.localAddr.IP); ok {
		in.local = netip.AddrPortFrom(local.Unmap(), uint16(c.localAddr.Port))
	}
	c.mu.RUnlock()
	if extra := c.extraCandidates.Load(); extra != nil {
		for _, m := range *extra {
			if ap := m.AddrPort(); ap.IsValid() {
				in.mapped = append(in.mapped, netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port()))
			}
		}
	}
	if env != nil {
		return in, env, ""
	}
	b := c.stunBind()
	if b == nil {
		return in, nil, "bind has no STUN hook"
	}
	if b.UsingTCPFallback() {
		return in, nil, "tcp"
	}
	var addrs []netip.Addr
	for _, o := range in.observers {
		addrs = append(addrs, o.Addr())
	}
	if bypass != nil && len(addrs) > 0 && !bypass(addrs) {
		return in, nil, "observer bypass routes not installed"
	}
	if in.obsA.IsValid() && len(in.observers) > 0 && !sameEgress(in.obsA, in.observers[0]) {
		return in, nil, "observers leave on different paths (exit node?)"
	}
	return in, &wgNatEnv{c: c, bind: b}, ""
}

// sameEgress reports whether the routing table sends a and b out with the
// same source address. Connecting UDP sockets sends nothing.
func sameEgress(a, b netip.AddrPort) bool {
	network := "udp4"
	if a.Addr().Is6() {
		network = "udp6"
	}
	source := func(target netip.AddrPort) net.IP {
		d := net.Dialer{Control: p2pControl()}
		c, err := d.Dial(network, target.String())
		if err != nil {
			return nil
		}
		defer c.Close()
		return c.LocalAddr().(*net.UDPAddr).IP
	}
	srcA := source(a)
	return srcA != nil && srcA.Equal(source(b))
}

// coordinatorEndpoint is the balancer address the coordinator peer uses:
// observer A.
func (c *P2PClient) coordinatorEndpoint() netip.AddrPort {
	c.mu.RLock()
	serverKey := c.serverPeerKey
	c.mu.RUnlock()
	if serverKey.IsZero() || c.device == nil {
		return netip.AddrPort{}
	}
	peer := c.device.LookupPeer(serverKey)
	if peer == nil {
		return netip.AddrPort{}
	}
	peer.endpoint.Lock()
	ep := peer.endpoint.val
	peer.endpoint.Unlock()
	if ep == nil {
		return netip.AddrPort{}
	}
	ap, err := netip.ParseAddrPort(ep.DstToString())
	if err != nil {
		return netip.AddrPort{}
	}
	return netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port())
}

func (c *P2PClient) sendNatReport(r natReport) {
	c.phase2.mu.Lock()
	c.phase2.seq++
	seq := c.phase2.seq
	c.phase2.mu.Unlock()
	msg := &P2PMessage{Subtype: P2PSubtypeNatReport, Payload: encodeNatReport(r)}
	copy(msg.PublicKey[:], c.myPublicKey[:])
	for i := range msg.Nonce {
		msg.Nonce[i] = byte(seq >> (8 * (7 - i)))
	}
	c.sendToServer(msg)
}

// peerListInterval is how often the maintenance loop polls the peer list:
// the hub's HubCaps poll interval when it sent one, never more often than
// p2pPeerListInterval.
func (c *P2PClient) peerListInterval() time.Duration {
	return max(p2pPeerListInterval, time.Duration(c.peerListEvery.Load()))
}

func (c *P2PClient) handleHubCaps(msg *P2PMessage) {
	caps, ok := decodeHubCaps(msg.Payload)
	if !ok {
		return
	}
	c.phase2.mu.Lock()
	first := c.phase2.caps == nil
	c.phase2.caps = &caps
	c.phase2.mu.Unlock()
	if on := caps.Caps&p2pCapIdleSweep != 0; c.hubSweep.Swap(on) != on {
		c.logf("[P2P] Coordinator turned the idle sweep %s", map[bool]string{true: "on", false: "off"}[on])
		if !on {
			c.mu.Lock()
			c.sweep = nil
			c.mu.Unlock()
		}
	}
	c.peerListEvery.Store(int64(time.Duration(caps.PollIntervalS) * time.Second))
	if first {
		c.logf("[P2P] Coordinator supports NAT reports (%d observers)", len(caps.Observers))
		c.phase2Tick()
	}
}

// handlePunchDecline applies the coordinator's reason for not relaying a
// punch. It ends a waiting attempt like the legacy empty relay (which also
// arrives, unless the pair was throttled) and holds the pair for
// retryAfter.
func (c *P2PClient) handlePunchDecline(msg *P2PMessage) {
	d, ok := decodePunchDecline(msg.Payload)
	if !ok {
		return
	}
	now := time.Now()
	c.mu.Lock()
	peer := c.peers[d.TargetID]
	if peer == nil {
		c.mu.Unlock()
		return
	}
	if d.RetryAfterS > 0 {
		if until := now.Add(time.Duration(d.RetryAfterS) * time.Second); until.After(peer.declineUntil) {
			peer.declineUntil = until
		}
	}
	delete(c.pendingPunch, d.TargetID)
	if peer.State == P2PStateTrying && c.sessions[d.TargetID] == nil {
		peer.State = P2PStateFailed
		peer.LastUsed = now
		peer.declines++
		peer.punchRequestedAt = time.Time{}
		c.rebuildIndexesLocked()
	}
	c.notePunchResultLocked(d.TargetID, fmt.Sprintf("declined by the coordinator (reason %d)", d.Reason), now)
	c.setRetryGateLocked(peer)
	c.mu.Unlock()
	c.logf("[P2P] Coordinator declined a punch to %d (reason %d, retry after %ds)", d.TargetID, d.Reason, d.RetryAfterS)
}

// reportPunchOutcome tells a Phase 2 hub how a punch ended.
func (c *P2PClient) reportPunchOutcome(peerID uint32, session *P2PSession, outcome, stage uint8, endpoint netip.AddrPort) {
	p := &c.phase2
	p.mu.Lock()
	enabled := p.caps != nil && p.caps.Caps&p2pCapOutcome != 0
	self := natV2Unknown
	if p.selfOK {
		self = p.self.class
	}
	p.mu.Unlock()
	if !enabled || session == nil {
		return
	}
	c.mu.RLock()
	facing := session.peerFacing
	c.mu.RUnlock()
	elapsed := time.Since(session.createdAt).Milliseconds()
	o := punchOutcome{
		Nonce: session.Nonce, PeerID: peerID, Outcome: outcome, Stage: stage,
		PathType:  p2pPathTypeNone,
		ElapsedMs: uint16(min(int(elapsed), 0xffff)),
		PktsSent:  uint16(min(int(session.punchesSent.Load()), 0xffff)),
		SelfClass: self, PeerClass: natV2Unknown,
	}
	if ap := facing.AddrPort(); ap.IsValid() {
		o.PeerFacing = netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port())
	}
	if endpoint.IsValid() {
		o.PathType = punchPathType(session, endpoint)
	}
	msg := &P2PMessage{Subtype: P2PSubtypePunchOutcome, TargetID: peerID, Nonce: session.Nonce, Payload: encodePunchOutcome(o)}
	copy(msg.PublicKey[:], c.myPublicKey[:])
	c.sendToServer(msg)
}

// punchPathType names the kind of address a direct path ended up on.
func punchPathType(session *P2PSession, endpoint netip.AddrPort) uint8 {
	addr := endpoint.Addr().Unmap()
	udp := net.UDPAddrFromAddrPort(netip.AddrPortFrom(addr, endpoint.Port()))
	switch {
	case addr.Is6():
		return p2pPathIPv6
	case !isPublicInternetPunchAddr(*udp):
		return p2pPathLAN
	case equalUDPAddr(normalizeUDPAddr(session.ObservedAddr), normalizeUDPAddr(*udp)):
		return p2pPathReflexive
	}
	for _, candidate := range session.CandidateAddrs {
		if equalUDPAddr(normalizeUDPAddr(candidate), normalizeUDPAddr(*udp)) {
			return p2pPathReflexive
		}
	}
	return p2pPathPredicted
}

func endpointAddrPort(s string) netip.AddrPort {
	ap, err := netip.ParseAddrPort(s)
	if err != nil {
		return netip.AddrPort{}
	}
	return ap
}

func natClassName(c uint8) string {
	return [...]string{"public", "mapped", "eim", "eim-unverified", "edm-seq", "edm-block", "edm-wide", "unknown"}[clampNATClass(c)]
}

func natFilterName(f uint8) string {
	return [...]string{"eif", "adf", "apdf", "apdf-or-adf", "unknown"}[clampNATFilter(f)]
}

// wgNatEnv runs classification on the real network: STUN from the WireGuard
// socket, probes through the hub, samples from fresh sockets.
type wgNatEnv struct {
	c    *P2PClient
	bind P2PSTUNBind
}

func (e *wgNatEnv) stun(ctx context.Context, server netip.AddrPort) (netip.AddrPort, bool) {
	ep, err := e.c.device.net.bind.ParseEndpoint(server.String())
	if err != nil {
		return netip.AddrPort{}, false
	}
	for try := 0; try < 2 && ctx.Err() == nil; try++ {
		txid := p2pNewTxid()
		ch, cancel, ok := e.c.phase2.stun.expect(txid, server)
		if !ok {
			return netip.AddrPort{}, false
		}
		if e.c.device.net.bind.Send([][]byte{p2pSTUNRequest(txid)}, ep) != nil {
			cancel()
			return netip.AddrPort{}, false
		}
		mapped, ok := p2pSTUNWait(ctx, ch, p2pSTUNTimeout)
		cancel()
		if ok {
			return mapped, true
		}
	}
	return netip.AddrPort{}, false
}

func (e *wgNatEnv) filterProbe(ctx context.Context, from netip.AddrPort, index uint8, port uint16) bool {
	txid := p2pNewTxid()
	ch, cancel, ok := e.c.phase2.stun.expect(txid, from)
	if !ok {
		return false
	}
	defer cancel()
	e.c.mu.RLock()
	epoch := e.c.epoch
	e.c.mu.RUnlock()
	e.c.sendNatReport(natReport{Caps: p2pPhase2Caps, Class: natV2Unknown, Filter: natFilterUnknown,
		Epoch: uint32(epoch), Flags: natFlagFilterProbe, Probe: &natProbeRequest{Observer: index, Txid: txid, Port: port}})
	_, arrived := p2pSTUNWait(ctx, ch, p2pFilterProbeWait)
	return arrived
}

func (e *wgNatEnv) sample(ctx context.Context, server netip.AddrPort, n int, spacing time.Duration) []p2pAllocSample {
	return sampleAllocation(ctx, server, n, spacing)
}
