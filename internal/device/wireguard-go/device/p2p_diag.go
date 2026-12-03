package device

import (
	"encoding/hex"
	"fmt"
	"sort"
	"sync"
	"time"
)

// P2P diagnostics: what the client did and why, readable from the host
// without the verbose WireGuard log (the apps run it at error level). The
// event ring holds the client's own control-plane lines (registers, epochs,
// punches, promotions, teardowns), never packet-path ones, and never a key
// other than a public one.

// p2pEventLogSize bounds the event ring.
const p2pEventLogSize = 512

// P2PEvent is one line of the client's event ring.
type P2PEvent struct {
	At   time.Time `json:"at"`
	Text string    `json:"text"`
}

type p2pEventLog struct {
	mu   sync.Mutex
	buf  [p2pEventLogSize]P2PEvent
	next int
	full bool
}

func (l *p2pEventLog) add(at time.Time, text string) {
	l.mu.Lock()
	l.buf[l.next] = P2PEvent{At: at, Text: text}
	l.next++
	if l.next == len(l.buf) {
		l.next, l.full = 0, true
	}
	l.mu.Unlock()
}

// snapshot returns the events oldest first.
func (l *p2pEventLog) snapshot() []P2PEvent {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.full {
		return append([]P2PEvent(nil), l.buf[:l.next]...)
	}
	out := make([]P2PEvent, 0, len(l.buf))
	out = append(out, l.buf[l.next:]...)
	return append(out, l.buf[:l.next]...)
}

// logf records a control-plane event and logs it at verbose level.
func (c *P2PClient) logf(format string, args ...any) {
	text := fmt.Sprintf(format, args...)
	c.events.add(time.Now(), text)
	if c.device != nil && c.device.log != nil {
		c.device.log.Verbosef("%s", text)
	}
}

// logErrf is logf at error level.
func (c *P2PClient) logErrf(format string, args ...any) {
	text := fmt.Sprintf(format, args...)
	c.events.add(time.Now(), text)
	if c.device != nil && c.device.log != nil {
		c.device.log.Errorf("%s", text)
	}
}

// notePunchResultLocked records the last punch result of peer for the
// diagnostics. c.mu must be held.
func (c *P2PClient) notePunchResultLocked(peerID uint32, result string, now time.Time) {
	if peer := c.peers[peerID]; peer != nil {
		peer.lastPunchResult, peer.lastPunchAt = result, now
	}
}

// P2PPeerDiagnostics is one discovered peer as the diagnostics show it.
type P2PPeerDiagnostics struct {
	ID         uint32 `json:"id"`
	PublicKey  string `json:"public_key"`
	Name       string `json:"name,omitempty"`
	AssignedIP string `json:"assigned_ip,omitempty"`
	State      string `json:"state"`
	// Path is "direct" while a direct WireGuard path carries the peer's
	// traffic, otherwise "relay".
	Path          string    `json:"path"`
	Endpoint      string    `json:"endpoint,omitempty"`
	ObservedAddr  string    `json:"observed_addr,omitempty"`
	LocalAddr     string    `json:"local_addr,omitempty"`
	NATType       string    `json:"nat_type"`
	P2PCapable    bool      `json:"p2p_capable"`
	PunchAttempts int       `json:"punch_attempts"`
	Declines      int       `json:"declines,omitempty"`
	LastPunch     string    `json:"last_punch_result,omitempty"`
	LastPunchAt   time.Time `json:"last_punch_at,omitzero"`
	PunchAsked    time.Time `json:"punch_requested_at,omitzero"`
	RetryAt       time.Time `json:"retry_at,omitzero"`
	Established   time.Time `json:"established_at,omitzero"`
	LastHandshake time.Time `json:"last_handshake,omitzero"`
	LastSeen      time.Time `json:"last_seen,omitzero"`
	Sweep         bool      `json:"sweep_pending,omitempty"`
	RelayPinned   bool      `json:"relay_pinned,omitempty"`
}

// P2PDiagnostics is the client's state for the host's diagnostics.
type P2PDiagnostics struct {
	MyID          uint32               `json:"my_id"`
	PublicKey     string               `json:"public_key"`
	ObservedAddr  string               `json:"observed_addr,omitempty"`
	LocalAddr     string               `json:"local_addr,omitempty"`
	Candidates    []string             `json:"candidates"`
	Epoch         uint64               `json:"epoch"`
	EpochAt       time.Time            `json:"epoch_at,omitzero"`
	EpochReason   string               `json:"epoch_reason,omitempty"`
	NATClass      string               `json:"nat_class"`
	NATFilter     string               `json:"nat_filter"`
	HubPhase2     bool                 `json:"hub_phase2"`
	NetChanges    uint64               `json:"network_changes"`
	NetMoves      uint64               `json:"network_moves"`
	LastNetChange time.Time            `json:"last_network_change,omitzero"`
	StaleDirect   uint64               `json:"stale_direct_teardowns"`
	SweepPending  int                  `json:"sweep_pending"`
	SweepSent     uint64               `json:"sweep_attempts"`
	Direct        int                  `json:"direct"`
	Relay         int                  `json:"relay"`
	Peers         []P2PPeerDiagnostics `json:"peers"`
	Events        []P2PEvent           `json:"events"`
}

// Diagnostics returns the client's state: per peer, the path, endpoint,
// NAT type and last punch result; for this device, the epoch, the NAT
// class and the network-change counters; and the recent events.
func (c *P2PClient) Diagnostics() P2PDiagnostics {
	if c == nil {
		return P2PDiagnostics{}
	}
	now := time.Now()
	d := P2PDiagnostics{PublicKey: hex.EncodeToString(c.myPublicKey[:]), Candidates: []string{}, Peers: []P2PPeerDiagnostics{}}

	p2 := &c.phase2
	p2.mu.Lock()
	d.HubPhase2 = p2.caps != nil
	class, filter := natV2Unknown, natFilterUnknown
	if p2.selfOK {
		class, filter = p2.self.class, p2.self.filter
	}
	p2.mu.Unlock()
	d.NATClass, d.NATFilter = natClassName(class), natFilterName(filter)

	type handshake struct {
		key NoisePublicKey
		at  int64
	}
	c.mu.RLock()
	d.MyID = c.myID
	if isUsablePunchAddr(c.observedAddr) {
		d.ObservedAddr = c.observedAddr.String()
	}
	if c.localAddr.Port != 0 {
		d.LocalAddr = c.localAddr.String()
	}
	for _, a := range c.registered {
		d.Candidates = append(d.Candidates, a.String())
	}
	d.Epoch, d.EpochAt, d.EpochReason = c.epoch, c.epochAt, c.epochReason
	d.NetChanges, d.NetMoves, d.LastNetChange = c.netChanges, c.netMoves, c.lastNetChange
	d.StaleDirect, d.SweepPending, d.SweepSent = c.staleDirect, len(c.sweep), c.sweepSent
	keys := make([]handshake, 0, len(c.peers))
	for id, p := range c.peers {
		e := P2PPeerDiagnostics{
			ID: id, PublicKey: hex.EncodeToString(p.PublicKey[:]), Name: c.peerNames[p.PublicKey],
			State: p2pStateName(p.State), Path: "relay", NATType: natTypeName(p.NATType), P2PCapable: p.P2PCapable,
			PunchAttempts: p.PunchAttempts, Declines: p.declines, LastPunch: p.lastPunchResult, LastPunchAt: p.lastPunchAt,
			PunchAsked: p.punchRequestedAt, Established: p.EstablishedAt, LastSeen: p.LastSeen,
		}
		if len(p.AssignedIP.To4()) == 4 {
			e.AssignedIP = p.AssignedIP.String()
			e.RelayPinned = c.isRelayPinnedOrDeniedLocked(p.AssignedIP)
		}
		if p.ObservedAddr.Port != 0 {
			e.ObservedAddr = p.ObservedAddr.String()
		}
		if p.LocalAddr.Port != 0 {
			e.LocalAddr = p.LocalAddr.String()
		}
		if p.State == P2PStateEstablished {
			e.Path = "direct"
			if p.Endpoint != nil {
				e.Endpoint = p.Endpoint.DstToString()
			}
			d.Direct++
		} else {
			d.Relay++
		}
		if p.State != P2PStateEstablished && p.State != P2PStateTrying {
			if at := c.retryAtLocked(p); at.After(now) {
				e.RetryAt = at
			}
		}
		_, e.Sweep = c.sweep[id]
		d.Peers = append(d.Peers, e)
		keys = append(keys, handshake{key: p.PublicKey})
	}
	c.mu.RUnlock()

	// WireGuard's last handshake with each direct peer (outside c.mu: the
	// peer table has its own lock).
	if c.device != nil {
		for i := range d.Peers {
			if d.Peers[i].State != "established" {
				continue
			}
			if peer := c.device.LookupPeer(keys[i].key); peer != nil {
				if ns := peer.lastHandshakeNano.Load(); ns > 0 {
					d.Peers[i].LastHandshake = time.Unix(0, ns)
				}
			}
		}
	}
	sort.Slice(d.Peers, func(i, j int) bool { return d.Peers[i].ID < d.Peers[j].ID })
	d.Events = c.events.snapshot()
	return d
}

func p2pStateName(s P2PState) string {
	switch s {
	case P2PStateDiscovered:
		return "discovered"
	case P2PStateTrying:
		return "trying"
	case P2PStateEstablished:
		return "established"
	case P2PStateFailed:
		return "failed"
	}
	return "unknown"
}

func natTypeName(t NATType) string {
	switch t {
	case NATNone:
		return "none"
	case NATFullCone:
		return "full-cone"
	case NATRestricted:
		return "restricted"
	case NATPortRestricted:
		return "port-restricted"
	case NATSymmetric:
		return "symmetric"
	}
	return "unknown"
}
