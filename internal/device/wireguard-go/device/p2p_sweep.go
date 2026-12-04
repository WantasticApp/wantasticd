package device

import (
	"net"
	"sort"
	"time"
)

// The idle sweep: peers the coordinator lists are punched without waiting
// for traffic to them. Before it, only traffic (ObserveDestination) and the
// epoch-start pre-warm of the exit node and recently direct peers ever asked
// for a punch, so an idle peer stayed on the relay for good, and a direct
// path that went quiet and was torn down only came back when traffic or the
// next epoch asked for it.
//
// Budget (design §3.2, hub cost): every punch this side asks for without
// traffic to the peer spends from one budget of p2pSweepMaxPerEpoch per
// network epoch, refilled when an epoch starts. That covers the sweep, the
// epoch-start pre-warm (exit node first, then recently direct peers), the
// re-punch of direct paths after a move and the fresh attempt for a failed
// peer that reconnected; only punches that traffic asks for
// (ObserveDestination) are left out. The sweep queue never holds more than
// the budget has left, so a long first peer list, repeated network.changed
// calls that move nothing (Android sends one per net_handle change) and
// direct paths going quiet cannot grow it past the cap. The queue drains at
// p2pSweepPerTick attempts per maintenance tick (5 s). Every attempt still
// goes through tryP2PByID, so pins, denies, running attempts and the
// coordinator's punch window apply, and a peer is only taken from the queue
// once its own retry time (backoff, decline hold, the 30-minute pair hold)
// has passed. An epoch that starts only because the last one grew old
// (nothing moved on this side) queues no failed pair again: the same NATs
// would fail the same way.
const (
	p2pSweepPerTick     = 2
	p2pSweepMaxPerEpoch = 64
	// p2pEpochAgeReason is startEpochLocked's reason for an epoch that
	// started because the previous one reached p2pEpochMaxAge.
	p2pEpochAgeReason = "epoch age"
)

// Where the sweep runs: only embedded mode (the app extension, where it
// keeps idle peers direct as the macOS app did) sets sweepLocal, and only
// while the hub's last HubCaps carries p2pCapIdleSweep, so the hub can turn
// it off (or on) without a release. A hub that never sent the bit keeps it
// off: the sweep pulls every punchable peer of a tenant towards an
// always-on direct mesh, which small routers and the coordinator pay for,
// so it must be asked for. Daemons punch idle peers only to pre-warm the
// selected exit node and recently direct peers (prewarm), to re-punch after
// a move and to retry a failed peer that reconnected, and they trim direct
// paths that stay idle (p2pDirectIdleTrim). Neither the sweep nor pre-warm
// runs while the hub link is on the TCP/TLS fallback, where UDP is most
// likely blocked and every punch would only add relay traffic.

// sweepActive reports whether the idle sweep may queue peers now.
func (c *P2PClient) sweepActive() bool {
	return c.sweepLocal.Load() && c.hubSweep.Load()
}

// sweepIdleLocked queues peer id for the idle sweep where the sweep runs.
// c.mu must be held.
func (c *P2PClient) sweepIdleLocked(id uint32) {
	if c.sweepActive() {
		c.sweepAddLocked(id)
	}
}

// onTCPFallback reports whether the hub link currently runs over the
// TCP/TLS fallback.
func (c *P2PClient) onTCPFallback() bool {
	b := c.stunBind()
	return b != nil && b.UsingTCPFallback()
}

// idleLeftLocked is what is left of this epoch's budget for punches no
// traffic asked for. c.mu must be held.
func (c *P2PClient) idleLeftLocked() int {
	return max(0, p2pSweepMaxPerEpoch-c.idleSpent)
}

// sweepAddLocked queues peer id for an idle-sweep attempt, unless the queue
// already holds what is left of the epoch's budget. c.mu must be held.
func (c *P2PClient) sweepAddLocked(id uint32) bool {
	if _, ok := c.sweep[id]; ok {
		return true
	}
	if len(c.sweep) >= c.idleLeftLocked() {
		return false
	}
	if c.sweep == nil {
		c.sweep = make(map[uint32]struct{})
	}
	c.sweep[id] = struct{}{}
	return true
}

// queueIdleAttempts queues punches no traffic asked for (pre-warm,
// re-punch after a move, a reconnected peer), in order, while the epoch's
// budget lasts. A punch the full attempt queue refused goes back to the
// sweep. c.mu must not be held.
func (c *P2PClient) queueIdleAttempts(ids []uint32) {
	for _, id := range ids {
		c.mu.Lock()
		if c.idleLeftLocked() == 0 {
			c.mu.Unlock()
			return
		}
		c.idleSpent++
		c.mu.Unlock()
		if !c.queueP2PAttempt(id) {
			c.mu.Lock()
			c.idleSpent--
			c.sweepAddLocked(id)
			c.mu.Unlock()
		}
	}
}

// sweepEpochLocked refills the queue at an epoch start. c.mu must be held.
func (c *P2PClient) sweepEpochLocked(reason string) {
	if !c.sweepActive() {
		return
	}
	ids := make([]uint32, 0, len(c.peers))
	for id, peer := range c.peers {
		switch {
		case !peer.P2PCapable, peer.State == P2PStateTrying, peer.State == P2PStateEstablished:
		case peer.State == P2PStateFailed && reason == p2pEpochAgeReason:
		default:
			ids = append(ids, id)
		}
	}
	// The same peers first at every epoch, by ID, which the coordinator
	// assigns in order of registration.
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	for _, id := range ids {
		if !c.sweepAddLocked(id) {
			break
		}
	}
}

// sweepReadyLocked reports whether queued peer may be punched now (ready),
// or leaves the queue without a punch (drop). c.mu must be held.
func (c *P2PClient) sweepReadyLocked(peer *DiscoveredPeer, now time.Time) (ready, drop bool) {
	if peer == nil || !peer.P2PCapable || peer.PublicKey.IsZero() || len(peer.AssignedIP.To4()) != net.IPv4len ||
		(!c.serverPeerKey.IsZero() && peer.PublicKey.Equals(c.serverPeerKey)) {
		return false, true
	}
	if peer.State == P2PStateTrying || peer.State == P2PStateEstablished || c.isRelayPinnedOrDeniedLocked(peer.AssignedIP) {
		return false, true
	}
	return !now.Before(c.retryAtLocked(peer)), false
}

// sweepTick queues up to p2pSweepPerTick attempts from the sweep queue. It
// runs from the maintenance tick once this device is registered.
func (c *P2PClient) sweepTick(now time.Time) {
	if c.onTCPFallback() {
		return // the queue waits for the link to return to UDP
	}
	c.mu.Lock()
	if c.myID == 0 || len(c.sweep) == 0 {
		c.mu.Unlock()
		return
	}
	ids := make([]uint32, 0, len(c.sweep))
	for id := range c.sweep {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	limit := min(p2pSweepPerTick, c.idleLeftLocked())
	var due []uint32
	for _, id := range ids {
		ready, drop := c.sweepReadyLocked(c.peers[id], now)
		if drop {
			delete(c.sweep, id)
			continue
		}
		if ready && len(due) < limit {
			delete(c.sweep, id)
			due = append(due, id)
		}
	}
	c.sweepSent += uint64(len(due))
	c.idleSpent += len(due)
	c.mu.Unlock()
	for _, id := range due {
		if !c.queueP2PAttempt(id) {
			// The attempt queue is full; try again next tick.
			c.mu.Lock()
			c.sweepSent--
			c.idleSpent--
			c.sweepAddLocked(id)
			c.mu.Unlock()
		}
	}
}
