package device

import (
	"net"
	"strconv"
	"time"
)

// NetworkChanged tells the P2P client that the host's network path changed:
// Wi-Fi, Ethernet or cellular came or went, or an address moved (the macOS
// app extension forwards NWPathMonitor updates). It gathers and registers
// this device's candidates at once instead of on the next maintenance tick,
// and lets every peer punch again without waiting out its retry backoff.
// When the candidates moved, direct paths go back to the relay and are
// punched again right away: the remote NAT only admits the old address, so
// they would otherwise stay dark until p2pDirectStaleAfter. It reports
// whether the candidates moved.
//
// The candidates are compared with those at Start or at the last call, not
// with the last registration: the maintenance loop registers on its own
// timer, and one that ran between the move and this call would hide the
// move. A router port mapping (the extra candidates) is left out of the
// comparison; its updates alone are not a move. Nor is a new IPv6 address
// in the same /64 (macOS and iOS rotate their temporary addresses, and a
// path update often comes with one): the uplink, its NAT and every direct
// path's mapping are unchanged. On macOS the IPv6 socket's source address
// is pinned (conn.repinIPv6Source) and does not follow by itself; register
// re-pins it to an announced address when the pinned one left the interface
// or is no longer announced, and a send that fails from a vanished source
// re-pins and retries. The tunnel's own interface and addresses are never candidates
// (collectLocalCandidates skips the tunnel by name and its addresses by
// Device.SetOwnAddresses), so the tunnel coming up or its settings changing
// cannot count as a move either.
//
// A move starts a network epoch if registering did not (the maintenance
// loop may have registered the new candidates first), so the re-punches
// spend a fresh budget (p2p_sweep.go) and no pair hold from the old network
// applies.
func (c *P2PClient) NetworkChanged() bool {
	if c == nil || c.closed.Load() {
		return false
	}
	c.mu.RLock()
	epoch := c.epoch
	c.mu.RUnlock()
	c.register()
	now := time.Now()
	c.mu.Lock()
	moved := c.netChangeCandidates != nil && !sameCandidateNetworks(c.netChangeCandidates, c.registeredLocal)
	c.netChangeCandidates = append([]net.UDPAddr{}, c.registeredLocal...)
	c.netChanges++
	c.lastNetChange = now
	if moved {
		c.netMoves++
		if c.epoch == epoch {
			c.requestEpochLocked(now, "network moved")
		}
	}
	c.mu.Unlock()

	teardown, repunch := c.resetForNetworkChange(moved, now)
	for _, t := range teardown {
		c.teardownDirect(t)
	}
	c.queueIdleAttempts(repunch)
	c.logf("[P2P] Network changed: candidates moved=%v, %d direct path(s) punched again", moved, len(repunch))
	return moved
}

// Epoch returns the current network epoch's number.
func (c *P2PClient) Epoch() uint64 {
	if c == nil {
		return 0
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.epoch
}

// StartEpochSince starts a network epoch for reason unless one started
// after epoch (an Epoch reading): a wake from sleep whose network.changed
// handling already started one ("network moved") must not spend a second
// budget. It sends no Register: the caller's NetworkChanged just sent one,
// from which the coordinator relearns the observed address a NAT may have
// changed during the sleep. It reports whether it started one.
func (c *P2PClient) StartEpochSince(epoch uint64, reason string) bool {
	if c == nil || c.closed.Load() {
		return false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.epoch != epoch {
		return false
	}
	// Not spaced by p2pEpochMinGap: the host reports a wake, which is not
	// a flapping signal, and the mappings it cost are gone now.
	c.startEpochLocked(time.Now(), reason)
	return true
}

// CandidatesMoved reports whether this device's interface candidates are on
// other networks than at Start or at the last NetworkChanged, by the same
// comparison NetworkChanged makes. It sends nothing and changes nothing: the
// host asks it before reopening its sockets, which only a move needs.
func (c *P2PClient) CandidatesMoved() bool {
	if c == nil || c.closed.Load() {
		return false
	}
	_, _, local := c.announcedCandidates()
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.netChangeCandidates != nil && !sameCandidateNetworks(c.netChangeCandidates, local)
}

// resetForNetworkChange clears every peer's retry backoff and, when moved,
// returns the direct paths to tear down and the peers to punch again.
func (c *P2PClient) resetForNetworkChange(moved bool, now time.Time) (teardown []p2pDirectTeardown, repunch []uint32) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for id, peer := range c.peers {
		switch peer.State {
		case P2PStateFailed:
			// A new network is a new chance: the idle sweep or the next
			// packet tries again.
			peer.State = P2PStateDiscovered
			peer.PunchAttempts = 0
			if peer.P2PCapable {
				c.sweepAddLocked(id)
			}
		case P2PStateTrying:
			if !moved {
				continue
			}
			// The attempt punches from the old address.
			c.discardSessionLocked(id)
			peer.State = P2PStateDiscovered
			peer.PunchAttempts = 0
			c.sweepAddLocked(id)
			repunch = append(repunch, id)
		case P2PStateEstablished:
			if !moved {
				continue
			}
			teardown = append(teardown, p2pDirectTeardown{
				publicKey:  peer.PublicKey,
				assignedIP: append(net.IP(nil), peer.AssignedIP...),
				relayPeer:  peer.RelayPeer,
			})
			c.discardSessionLocked(id)
			peer.State = P2PStateDiscovered
			peer.Endpoint = nil
			peer.EstablishedAt = time.Time{}
			peer.PunchAttempts = 0
			peer.LastUsed = now
			c.notePunchResultLocked(id, "network moved; direct path dropped", now)
			// The punch below may land inside the coordinator's window
			// of an earlier request and be refused; the sweep retries it.
			c.sweepAddLocked(id)
			repunch = append(repunch, id)
		}
		if gate := c.attemptGates[id]; gate != nil {
			gate.Store(0)
		}
	}
	c.rebuildIndexesLocked()
	return teardown, repunch
}

// sameUDPAddrSet reports whether a and b hold the same addresses, in any
// order.
func sameUDPAddrSet(a, b []net.UDPAddr) bool {
	if len(a) != len(b) {
		return false
	}
	seen := make(map[string]int, len(a))
	for _, addr := range a {
		n := normalizeUDPAddr(addr)
		seen[n.String()]++
	}
	for _, addr := range b {
		n := normalizeUDPAddr(addr)
		key := n.String()
		if seen[key] == 0 {
			return false
		}
		seen[key]--
	}
	return true
}

// sameCandidateNetworks reports whether a and b put this device on the same
// networks: the same IPv4 candidates, and IPv6 candidates in the same /64s,
// in any order.
func sameCandidateNetworks(a, b []net.UDPAddr) bool {
	key := func(addr net.UDPAddr) string {
		n := normalizeUDPAddr(addr)
		if n.IP.To4() == nil && len(n.IP) == net.IPv6len {
			prefix := append(net.IP(nil), n.IP[:8]...)
			prefix = append(prefix, make(net.IP, 8)...)
			return net.JoinHostPort(prefix.String()+"/64", strconv.Itoa(n.Port))
		}
		return n.String()
	}
	set := func(addrs []net.UDPAddr) map[string]struct{} {
		m := make(map[string]struct{}, len(addrs))
		for _, addr := range addrs {
			m[key(addr)] = struct{}{}
		}
		return m
	}
	sa, sb := set(a), set(b)
	if len(sa) != len(sb) {
		return false
	}
	for k := range sa {
		if _, ok := sb[k]; !ok {
			return false
		}
	}
	return true
}
