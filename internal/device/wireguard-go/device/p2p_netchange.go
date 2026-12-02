package device

import (
	"net"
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
// comparison; its updates alone are not a move.
func (c *P2PClient) NetworkChanged() bool {
	if c == nil || c.closed.Load() {
		return false
	}
	c.register()
	c.mu.Lock()
	moved := c.netChangeCandidates != nil && !sameUDPAddrSet(c.netChangeCandidates, c.registeredLocal)
	c.netChangeCandidates = append([]net.UDPAddr{}, c.registeredLocal...)
	c.mu.Unlock()

	teardown, repunch := c.resetForNetworkChange(moved, time.Now())
	for _, t := range teardown {
		c.teardownDirect(t)
	}
	for _, id := range repunch {
		c.queueP2PAttempt(id)
	}
	c.device.log.Verbosef("[P2P] Network changed: candidates moved=%v, %d direct path(s) punched again", moved, len(repunch))
	return moved
}

// resetForNetworkChange clears every peer's retry backoff and, when moved,
// returns the direct paths to tear down and the peers to punch again.
func (c *P2PClient) resetForNetworkChange(moved bool, now time.Time) (teardown []p2pDirectTeardown, repunch []uint32) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for id, peer := range c.peers {
		switch peer.State {
		case P2PStateFailed:
			// A new network is a new chance: the next packet tries again.
			peer.State = P2PStateDiscovered
			peer.PunchAttempts = 0
		case P2PStateTrying:
			if !moved {
				continue
			}
			// The attempt punches from the old address.
			c.discardSessionLocked(id)
			peer.State = P2PStateDiscovered
			peer.PunchAttempts = 0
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
