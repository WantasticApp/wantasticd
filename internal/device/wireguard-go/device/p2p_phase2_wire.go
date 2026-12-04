package device

import (
	"encoding/binary"
	"net/netip"
)

// Phase 2 P2P subtypes (ISPApp-TunnelHub docs/p2p-traversal-design-2026-12.md
// §5). Each payload starts with a version byte, then fixed fields, then an
// optional TLV tail (type u8, len u8, value). Old agents ignore subtypes they
// do not know (HandleMessage has no default case) and old hubs ignore 9 and
// 12 (their dispatch only handles 3 and 4), so nothing here changes the
// 84-byte header or subtypes 1-8. The hub keeps an identical copy of these
// encoders in internal/wg/userspace/wireguard-go/device/coordinator_phase2_wire.go.
const (
	P2PSubtypeNatReport    = 9  // client -> hub: NAT classification of this network epoch
	P2PSubtypeHubCaps      = 10 // hub -> client: observers, budgets, capabilities
	P2PSubtypePunchOutcome = 12 // client -> hub: how one punch attempt ended
	P2PSubtypePunchDecline = 13 // hub -> client: why a punch request got no relay
)

const p2pPhase2Version = 1

// Capability bits, NatReport.caps (what the client handles) and HubCaps.caps
// (what the hub offers).
const (
	p2pCapPlan        = 1 << 0
	p2pCapDecline     = 1 << 1
	p2pCapPeerRelay   = 1 << 2
	p2pCapRelayServer = 1 << 3
	p2pCapTCP         = 1 << 4
	p2pCapNativePeer  = 1 << 5
	p2pCapOutcome     = 1 << 6
	p2pCapPunchV2     = 1 << 7
	// p2pCapFilterProbe (HubCaps only): the hub's observer sends Rung 3e
	// filter probes on request.
	p2pCapFilterProbe = 1 << 8
	// p2pCapIdleSweep (HubCaps only): the hub allows the idle sweep, the
	// punching of listed peers no traffic asked for. Clients that may sweep
	// (embedded, app extension) only do while the hub's last HubCaps sets
	// it; a hub that never sent the bit, or an old hub, keeps it off.
	p2pCapIdleSweep = 1 << 9
)

// NAT classes, ranked easiest first (design §2.0). Out-of-range bytes read
// as unknown.
const (
	natV2Public uint8 = iota
	natV2Mapped
	natV2EIM
	natV2EIMUnverified
	natV2EDMSeq
	natV2EDMBlock
	natV2EDMWide
	natV2Unknown
	natV2Classes
)

// Filtering classes (Rung 3e).
const (
	natFilterEIF uint8 = iota
	natFilterADF
	natFilterAPDF
	natFilterAPDFOrADF
	natFilterUnknown
	natFilterClasses
)

// NatReport flags.
const (
	natFlagV6Global    = 1 << 0
	natFlagNAT64       = 1 << 1
	natFlagUDPBlocked  = 1 << 2
	natFlagOnTCP       = 1 << 3
	natFlagPCP         = 1 << 4
	natFlagUPnP        = 1 << 5
	natFlagNATPMP      = 1 << 6
	natFlagForPunch    = 1 << 7
	natFlagFilterProbe = 1 << 8
	natFlagCalibrate   = 1 << 9
	natFlagCGN100_64   = 1 << 10
	// natFlagCapsQuery marks a report that carries no classification yet; it
	// only asks a new hub for HubCaps (an old hub stays silent).
	natFlagCapsQuery = 1 << 11
)

// NatReport TLV types.
const (
	// natTLVFilterProbe asks for one Rung 3e probe: observer index u8 (1 or
	// 2; index 0 answers STUN and never probes), transaction ID 12 bytes and
	// destination port u16 (0 = the hub-observed port). The destination IP is
	// always the requester's hub-observed IP.
	natTLVFilterProbe = 1
)

// PunchOutcome outcomes and the §7 funnel stages a client reports.
const (
	punchOutcomeDirect uint8 = iota
	punchOutcomePeerRelay
	punchOutcomeRelay
	punchOutcomeAborted
	punchOutcomes
)

const (
	punchStageRegistered uint8 = iota
	punchStageClassified
	punchStageCandidates
	punchStageAttempted
	punchStagePunchReceived
	punchStageHandshake
	punchStagePromoted
	punchStageRelay
	punchStages
)

// PunchDecline reasons.
const (
	punchDeclineOffline uint8 = iota
	punchDeclineACL
	punchDeclineCooldown
	punchDeclineBudget
	punchDeclineSelfUnknown
)

const (
	natReportFixedLen    = 61
	punchOutcomeLen      = 42
	punchDeclineLen      = 8
	hubCapsMaxObservers  = 8
	natProbeTLVLen       = 15
	p2pPhase2AddrWireLen = 18
)

type natProbeRequest struct {
	Observer uint8
	Txid     [12]byte
	Port     uint16
}

type natReport struct {
	Version    uint8
	Caps       uint32
	Class      uint8
	Confidence uint8
	Filter     uint8
	ObsA, ObsB netip.AddrPort
	Stride     int16
	Lambda     uint8
	WinLo      uint16
	WinHi      uint16
	WinConf    uint8
	TTLPrime   uint8
	HubRTTMs   uint16
	Epoch      uint32
	Flags      uint16
	Probe      *natProbeRequest
}

type hubCaps struct {
	Version            uint8
	Caps               uint32
	Observers          []netip.AddrPort
	PollIntervalS      uint16
	MaxN               uint8
	MaxK               uint16
	HourlyProbes       uint16
	PeerFacingMismatch uint8
	CanaryFullTTL      uint8
}

type punchOutcome struct {
	Version    uint8
	Nonce      [8]byte
	PeerID     uint32
	Outcome    uint8
	Stage      uint8
	PathType   uint8
	ElapsedMs  uint16
	PktsSent   uint16
	SelfClass  uint8
	PeerClass  uint8
	PeerFacing netip.AddrPort
	RelayPort  uint16
}

type punchDecline struct {
	Version     uint8
	TargetID    uint32
	Reason      uint8
	RetryAfterS uint16
}

func putPhase2Addr(b []byte, ap netip.AddrPort) {
	if !ap.IsValid() {
		return
	}
	ip := ap.Addr().As16() // IPv4 as IPv4-mapped, like the 84-byte header
	copy(b[:16], ip[:])
	binary.BigEndian.PutUint16(b[16:18], ap.Port())
}

func phase2Addr(b []byte) netip.AddrPort {
	var raw [16]byte
	copy(raw[:], b[:16])
	port := binary.BigEndian.Uint16(b[16:18])
	addr := netip.AddrFrom16(raw).Unmap()
	if port == 0 || addr.IsUnspecified() {
		return netip.AddrPort{}
	}
	return netip.AddrPortFrom(addr, port)
}

func clampNATClass(c uint8) uint8 {
	if c >= natV2Classes {
		return natV2Unknown
	}
	return c
}

func clampNATFilter(f uint8) uint8 {
	if f >= natFilterClasses {
		return natFilterUnknown
	}
	return f
}

func encodeNatReport(r natReport) []byte {
	b := make([]byte, natReportFixedLen, natReportFixedLen+2+natProbeTLVLen)
	b[0] = p2pPhase2Version
	binary.BigEndian.PutUint32(b[1:5], r.Caps)
	b[5], b[6], b[7] = r.Class, r.Confidence, r.Filter
	putPhase2Addr(b[8:26], r.ObsA)
	putPhase2Addr(b[26:44], r.ObsB)
	binary.BigEndian.PutUint16(b[44:46], uint16(r.Stride))
	b[46] = r.Lambda
	binary.BigEndian.PutUint16(b[47:49], r.WinLo)
	binary.BigEndian.PutUint16(b[49:51], r.WinHi)
	b[51], b[52] = r.WinConf, r.TTLPrime
	binary.BigEndian.PutUint16(b[53:55], r.HubRTTMs)
	binary.BigEndian.PutUint32(b[55:59], r.Epoch)
	binary.BigEndian.PutUint16(b[59:61], r.Flags)
	if r.Probe != nil {
		b = append(b, natTLVFilterProbe, natProbeTLVLen, r.Probe.Observer)
		b = append(b, r.Probe.Txid[:]...)
		b = binary.BigEndian.AppendUint16(b, r.Probe.Port)
	}
	return b
}

// decodeNatReport reads a NatReport. A later version keeps the version-1
// fixed fields first; its tail is not read.
func decodeNatReport(b []byte) (natReport, bool) {
	var r natReport
	if len(b) < natReportFixedLen || b[0] == 0 {
		return r, false
	}
	r.Version = b[0]
	r.Caps = binary.BigEndian.Uint32(b[1:5])
	r.Class, r.Confidence, r.Filter = clampNATClass(b[5]), b[6], clampNATFilter(b[7])
	r.ObsA, r.ObsB = phase2Addr(b[8:26]), phase2Addr(b[26:44])
	r.Stride = int16(binary.BigEndian.Uint16(b[44:46]))
	r.Lambda = b[46]
	r.WinLo, r.WinHi = binary.BigEndian.Uint16(b[47:49]), binary.BigEndian.Uint16(b[49:51])
	r.WinConf, r.TTLPrime = b[51], b[52]
	r.HubRTTMs = binary.BigEndian.Uint16(b[53:55])
	r.Epoch = binary.BigEndian.Uint32(b[55:59])
	r.Flags = binary.BigEndian.Uint16(b[59:61])
	if r.Version != p2pPhase2Version {
		return r, true
	}
	for tail := b[natReportFixedLen:]; len(tail) >= 2; {
		kind, n := tail[0], int(tail[1])
		if len(tail) < 2+n {
			break
		}
		value := tail[2 : 2+n]
		if kind == natTLVFilterProbe && n >= natProbeTLVLen {
			p := &natProbeRequest{Observer: value[0], Port: binary.BigEndian.Uint16(value[13:15])}
			copy(p.Txid[:], value[1:13])
			r.Probe = p
		}
		tail = tail[2+n:]
	}
	return r, true
}

func encodeHubCaps(h hubCaps) []byte {
	observers := h.Observers
	if len(observers) > hubCapsMaxObservers {
		observers = observers[:hubCapsMaxObservers]
	}
	b := make([]byte, 6+len(observers)*p2pPhase2AddrWireLen+9)
	b[0] = p2pPhase2Version
	binary.BigEndian.PutUint32(b[1:5], h.Caps)
	b[5] = uint8(len(observers))
	off := 6
	for _, o := range observers {
		putPhase2Addr(b[off:off+p2pPhase2AddrWireLen], o)
		off += p2pPhase2AddrWireLen
	}
	binary.BigEndian.PutUint16(b[off:off+2], h.PollIntervalS)
	b[off+2] = h.MaxN
	binary.BigEndian.PutUint16(b[off+3:off+5], h.MaxK)
	binary.BigEndian.PutUint16(b[off+5:off+7], h.HourlyProbes)
	b[off+7], b[off+8] = h.PeerFacingMismatch, h.CanaryFullTTL
	return b
}

func decodeHubCaps(b []byte) (hubCaps, bool) {
	var h hubCaps
	if len(b) < 6 || b[0] == 0 {
		return h, false
	}
	h.Version = b[0]
	h.Caps = binary.BigEndian.Uint32(b[1:5])
	n := int(b[5])
	off := 6
	if n > hubCapsMaxObservers || len(b) < off+n*p2pPhase2AddrWireLen+9 {
		return h, false
	}
	for i := 0; i < n; i++ {
		h.Observers = append(h.Observers, phase2Addr(b[off:off+p2pPhase2AddrWireLen]))
		off += p2pPhase2AddrWireLen
	}
	h.PollIntervalS = binary.BigEndian.Uint16(b[off : off+2])
	h.MaxN = b[off+2]
	h.MaxK = binary.BigEndian.Uint16(b[off+3 : off+5])
	h.HourlyProbes = binary.BigEndian.Uint16(b[off+5 : off+7])
	h.PeerFacingMismatch, h.CanaryFullTTL = b[off+7], b[off+8]
	return h, true
}

func encodePunchOutcome(o punchOutcome) []byte {
	b := make([]byte, punchOutcomeLen)
	b[0] = p2pPhase2Version
	copy(b[1:9], o.Nonce[:])
	binary.BigEndian.PutUint32(b[9:13], o.PeerID)
	b[13], b[14], b[15] = o.Outcome, o.Stage, o.PathType
	binary.BigEndian.PutUint16(b[16:18], o.ElapsedMs)
	binary.BigEndian.PutUint16(b[18:20], o.PktsSent)
	b[20], b[21] = o.SelfClass, o.PeerClass
	putPhase2Addr(b[22:40], o.PeerFacing)
	binary.BigEndian.PutUint16(b[40:42], o.RelayPort)
	return b
}

func decodePunchOutcome(b []byte) (punchOutcome, bool) {
	var o punchOutcome
	if len(b) < punchOutcomeLen || b[0] == 0 {
		return o, false
	}
	o.Version = b[0]
	copy(o.Nonce[:], b[1:9])
	o.PeerID = binary.BigEndian.Uint32(b[9:13])
	o.Outcome, o.Stage, o.PathType = b[13], b[14], b[15]
	if o.Outcome >= punchOutcomes || o.Stage >= punchStages {
		return o, false
	}
	o.ElapsedMs = binary.BigEndian.Uint16(b[16:18])
	o.PktsSent = binary.BigEndian.Uint16(b[18:20])
	o.SelfClass, o.PeerClass = clampNATClass(b[20]), clampNATClass(b[21])
	o.PeerFacing = phase2Addr(b[22:40])
	o.RelayPort = binary.BigEndian.Uint16(b[40:42])
	return o, true
}

func encodePunchDecline(d punchDecline) []byte {
	b := make([]byte, punchDeclineLen)
	b[0] = p2pPhase2Version
	binary.BigEndian.PutUint32(b[1:5], d.TargetID)
	b[5] = d.Reason
	binary.BigEndian.PutUint16(b[6:8], d.RetryAfterS)
	return b
}

func decodePunchDecline(b []byte) (punchDecline, bool) {
	var d punchDecline
	if len(b) < punchDeclineLen || b[0] == 0 {
		return d, false
	}
	d.Version = b[0]
	d.TargetID = binary.BigEndian.Uint32(b[1:5])
	d.Reason = b[5]
	d.RetryAfterS = binary.BigEndian.Uint16(b[6:8])
	return d, true
}
