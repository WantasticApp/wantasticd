package device

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/hex"
	"math/rand"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// Phase 2 (design §8): classifyNATv2, NatReport per epoch, HubCaps gating,
// PunchOutcome and PunchDecline, and compatibility with today's hub.

var (
	testObsA = netip.MustParseAddrPort("172.239.44.171:51820")
	testObsB = []netip.AddrPort{
		netip.MustParseAddrPort("203.0.113.50:3478"),
		netip.MustParseAddrPort("203.0.113.50:3479"),
		netip.MustParseAddrPort("203.0.113.50:3480"),
	}
	testLocal = netip.MustParseAddrPort("192.168.1.20:51820")
)

// fakeNAT models one side's NAT for classifyNATv2: its mapping and
// filtering behaviour and, with poison, a router that keeps state for
// unsolicited packets and remaps a later colliding flow.
type fakeNAT struct {
	mu       sync.Mutex
	rng      *rand.Rand
	mapping  string // public, eim, seq, block, wide, pool
	filter   uint8
	poison   bool
	stride   int
	noise    int // other subscribers' allocations between two of ours
	pub      netip.Addr
	next     int
	answers  map[netip.AddrPort]bool
	mappings map[netip.AddrPort]netip.AddrPort
	sentTo   map[netip.AddrPort]bool
	poisoned map[netip.AddrPort]bool
	events   []string
	probes   []netip.AddrPort
	stuns    []netip.AddrPort
}

func newFakeNAT(mapping string, filter uint8) *fakeNAT {
	n := &fakeNAT{
		rng: rand.New(rand.NewSource(7)), mapping: mapping, filter: filter, stride: 1,
		pub: netip.MustParseAddr("198.51.100.9"), next: 20000,
		answers:  map[netip.AddrPort]bool{testObsA: true, testObsB[0]: true},
		mappings: map[netip.AddrPort]netip.AddrPort{}, sentTo: map[netip.AddrPort]bool{},
		poisoned: map[netip.AddrPort]bool{},
	}
	return n
}

func (n *fakeNAT) allocate() netip.AddrPort {
	switch n.mapping {
	case "public":
		return testLocal
	case "eim":
		return netip.AddrPortFrom(n.pub, testLocal.Port())
	case "seq":
		n.next += n.stride * (1 + n.noise)
		return netip.AddrPortFrom(n.pub, uint16(n.next))
	case "block":
		return netip.AddrPortFrom(n.pub, uint16(31744+n.rng.Intn(1024)))
	case "pool":
		return netip.AddrPortFrom(netip.AddrFrom4([4]byte{198, 51, 100, byte(10 + n.rng.Intn(200))}), uint16(1024+n.rng.Intn(60000)))
	default: // wide
		return netip.AddrPortFrom(n.pub, uint16(1024+n.rng.Intn(64000)))
	}
}

func (n *fakeNAT) stun(_ context.Context, server netip.AddrPort) (netip.AddrPort, bool) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.events = append(n.events, "stun "+server.String())
	n.stuns = append(n.stuns, server)
	n.sentTo[server] = true
	if !n.answers[server] {
		return netip.AddrPort{}, false
	}
	m, ok := n.mappings[server]
	if !ok {
		m = n.allocate()
		if n.mapping == "eim" && n.poisoned[server] {
			// The unsolicited packet's conntrack entry collides: remapped.
			m = netip.AddrPortFrom(n.pub, m.Port()+1000)
		}
		n.mappings[server] = m
	}
	return m, true
}

func (n *fakeNAT) filterProbe(_ context.Context, from netip.AddrPort, index uint8, _ uint16) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.events = append(n.events, "probe "+from.String())
	n.probes = append(n.probes, from)
	arrives := false
	switch {
	case n.mapping == "public" || n.filter == natFilterEIF:
		arrives = true
	case n.filter == natFilterADF:
		for to := range n.sentTo {
			arrives = arrives || to.Addr() == from.Addr()
		}
	default:
		arrives = n.sentTo[from]
	}
	if !arrives && n.poison {
		n.poisoned[from] = true
	}
	return arrives
}

func (n *fakeNAT) sample(_ context.Context, server netip.AddrPort, count int, _ time.Duration) []p2pAllocSample {
	n.mu.Lock()
	defer n.mu.Unlock()
	start := time.Now()
	out := make([]p2pAllocSample, 0, count)
	for i := 0; i < count; i++ {
		n.events = append(n.events, "sample "+server.String())
		out = append(out, p2pAllocSample{at: start.Add(time.Duration(i) * 10 * time.Millisecond), local: uint16(40000 + i), mapped: n.allocate()})
	}
	return out
}

func TestClassifyNATv2Profiles(t *testing.T) {
	for _, tc := range []struct {
		name        string
		nat         func() *fakeNAT
		observers   []netip.AddrPort
		mapped      []netip.AddrPort
		class       uint8
		filter      uint8
		wantSamples bool
	}{
		{name: "public", nat: func() *fakeNAT { return newFakeNAT("public", natFilterEIF) }, class: natV2Public, filter: natFilterEIF},
		{name: "eim+eif", nat: func() *fakeNAT { return newFakeNAT("eim", natFilterEIF) }, class: natV2EIM, filter: natFilterEIF},
		{name: "eim+adf", nat: func() *fakeNAT { return newFakeNAT("eim", natFilterADF) }, class: natV2EIM, filter: natFilterADF},
		{name: "eim+apdf", nat: func() *fakeNAT { return newFakeNAT("eim", natFilterAPDF) }, class: natV2EIM, filter: natFilterAPDF},
		// natlab finding 1: a probe from the STUN port would make this
		// router look endpoint-dependent; from the probe ports it does not.
		{name: "eim+apdf poison", nat: func() *fakeNAT { n := newFakeNAT("eim", natFilterAPDF); n.poison = true; return n }, class: natV2EIM, filter: natFilterAPDF},
		{name: "seq", nat: func() *fakeNAT { return newFakeNAT("seq", natFilterAPDF) }, class: natV2EDMSeq, filter: natFilterAPDF, wantSamples: true},
		{name: "seq stride 2", nat: func() *fakeNAT { n := newFakeNAT("seq", natFilterAPDF); n.stride = 2; return n }, class: natV2EDMSeq, filter: natFilterAPDF, wantSamples: true},
		{name: "pba1024", nat: func() *fakeNAT { return newFakeNAT("block", natFilterAPDF) }, class: natV2EDMBlock, filter: natFilterAPDF, wantSamples: true},
		{name: "sym64k", nat: func() *fakeNAT { return newFakeNAT("wide", natFilterAPDF) }, class: natV2EDMWide, filter: natFilterAPDF, wantSamples: true},
		{name: "arbitrary pooling", nat: func() *fakeNAT { return newFakeNAT("pool", natFilterAPDF) }, class: natV2EDMWide, filter: natFilterAPDF, wantSamples: true},
		{name: "two observer ports: ADF or APDF", observers: testObsB[:2], nat: func() *fakeNAT { return newFakeNAT("eim", natFilterAPDF) }, class: natV2EIM, filter: natFilterAPDFOrADF},
		{name: "old hub: balancer only, port kept", observers: []netip.AddrPort{}, nat: func() *fakeNAT { return newFakeNAT("eim", natFilterAPDF) }, class: natV2EIMUnverified, filter: natFilterUnknown},
		{name: "observer B silent", nat: func() *fakeNAT { n := newFakeNAT("eim", natFilterAPDF); n.answers[testObsB[0]] = false; return n }, class: natV2EIMUnverified, filter: natFilterUnknown},
		{name: "old balancer: hub observer only", nat: func() *fakeNAT { n := newFakeNAT("eim", natFilterADF); n.answers[testObsA] = false; return n }, class: natV2EIMUnverified, filter: natFilterADF},
		{name: "nothing answers", nat: func() *fakeNAT {
			n := newFakeNAT("eim", natFilterAPDF)
			n.answers = map[netip.AddrPort]bool{}
			return n
		}, class: natV2Unknown, filter: natFilterUnknown},
		{name: "verified router mapping", mapped: []netip.AddrPort{netip.MustParseAddrPort("198.51.100.9:51820")}, nat: func() *fakeNAT { return newFakeNAT("eim", natFilterAPDF) }, class: natV2Mapped, filter: natFilterAPDF},
		{name: "mapping behind a carrier NAT", mapped: []netip.AddrPort{netip.MustParseAddrPort("100.70.1.2:51820")}, nat: func() *fakeNAT { return newFakeNAT("eim", natFilterAPDF) }, class: natV2EIM, filter: natFilterAPDF},
	} {
		t.Run(tc.name, func(t *testing.T) {
			nat := tc.nat()
			observers := testObsB
			if tc.observers != nil {
				observers = tc.observers
			}
			r := classifyNATv2(context.Background(), nat, natInputs{obsA: testObsA, observers: observers, local: testLocal, mapped: tc.mapped})
			if r.class != tc.class || r.filter != tc.filter {
				t.Fatalf("class %s filter %s, want %s %s (events %v)", natClassName(r.class), natFilterName(r.filter),
					natClassName(tc.class), natFilterName(tc.filter), nat.events)
			}
			if got := len(r.samples) > 0; got != tc.wantSamples {
				t.Fatalf("allocation sample taken=%v, want %v", got, tc.wantSamples)
			}
			// Safety of the order: probes only from the probe ports, STUN
			// never to them, and the first probe before anything to B.
			for _, p := range nat.probes {
				if p == observers[0] {
					t.Fatal("a filter probe came from the STUN port")
				}
			}
			for _, s := range nat.stuns {
				for _, probePort := range observers[min(1, len(observers)):] {
					if s == probePort {
						t.Fatalf("STUN sent to probe port %s", s)
					}
				}
			}
			if len(observers) > 1 {
				for _, e := range nat.events {
					if e == "stun "+observers[0].String() {
						t.Fatal("observer B was queried before the EIF probe")
					}
					if e == "probe "+observers[1].String() {
						break
					}
				}
			}
		})
	}
}

func allocSamples(ports ...int) []p2pAllocSample {
	out := make([]p2pAllocSample, len(ports))
	start := time.Unix(1000, 0)
	for i, p := range ports {
		out[i] = p2pAllocSample{at: start.Add(time.Duration(i) * 10 * time.Millisecond), mapped: netip.AddrPortFrom(netip.MustParseAddr("198.51.100.9"), uint16(p))}
	}
	return out
}

func TestAnalyzeAllocation(t *testing.T) {
	for _, tc := range []struct {
		name          string
		samples       []p2pAllocSample
		class         uint8
		stride        int
		winLo, winHi  int
		checkedWindow bool
	}{
		{name: "stride 1", samples: allocSamples(1000, 1001, 1002, 1003, 1004, 1005), class: natV2EDMSeq, stride: 1},
		{name: "stride -2 with one jump", samples: allocSamples(5000, 4998, 4996, 4990, 4988, 4986), class: natV2EDMSeq, stride: -2},
		{name: "block", samples: allocSamples(31800, 32500, 31990, 32700, 32100, 32010), class: natV2EDMBlock,
			winLo: 31800 - 180, winHi: 32700 + 180, checkedWindow: true},
		{name: "wide", samples: allocSamples(1100, 40000, 9000, 60000, 2000, 30000), class: natV2EDMWide},
		{name: "too few answers", samples: allocSamples(1000, 1001, 1002), class: natV2Unknown},
		// natlab seq:noise=20: strangers between ours; read as edm-block
		// 5 times in 6 by the 4-of-5 rule alone.
		{name: "stride 1 with other subscribers", samples: allocSamples(10067, 10069, 10070, 10071, 10072, 10074), class: natV2EDMSeq, stride: 1},
		{name: "stride 2 with other subscribers", samples: allocSamples(500, 502, 506, 508, 510, 514), class: natV2EDMSeq, stride: 2},
		{name: "too many strangers is not sequential", samples: allocSamples(500, 501, 510, 511, 530, 531), class: natV2EDMBlock,
			winLo: 500 - 7, winHi: 531 + 7, checkedWindow: true},
		{name: "window clamped", samples: allocSamples(65000, 65530, 65100, 65200), class: natV2EDMBlock, winLo: 65000 - 177, winHi: 65535, checkedWindow: true},
	} {
		class, stride, lo, hi := analyzeAllocation(tc.samples)
		if class != tc.class || stride != tc.stride {
			t.Fatalf("%s: class %s stride %d, want %s %d", tc.name, natClassName(class), stride, natClassName(tc.class), tc.stride)
		}
		if tc.checkedWindow && (lo != tc.winLo || hi != tc.winHi) {
			t.Fatalf("%s: window [%d,%d], want [%d,%d]", tc.name, lo, hi, tc.winLo, tc.winHi)
		}
	}
	pooled := allocSamples(1000, 1001, 1002, 1003, 1004, 1005)
	pooled[3].mapped = netip.AddrPortFrom(netip.MustParseAddr("198.51.100.77"), 1003)
	if class, _, _, _ := analyzeAllocation(pooled); class != natV2EDMWide {
		t.Fatalf("a varying external IP is %s, want edm-wide", natClassName(class))
	}
}

// λ counts other subscribers' allocations per second inside the sample,
// in allocations (not ports) for strides other than 1.
func TestAllocationRate(t *testing.T) {
	busy := allocSamples(1000, 1004, 1008, 1012, 1016, 1020) // stride 2, one stranger between each pair
	if got := allocationRate(context.Background(), nil, testObsA, busy, 2); got != 50 {
		// 5 strangers in 50 ms is 100/s, clamped to 50.
		t.Fatalf("λ = %d, want the clamp 50", got)
	}
	slow := allocSamples(1000, 1002, 1003, 1004, 1005, 1006) // one stranger in 50 ms
	if got := allocationRate(context.Background(), nil, testObsA, slow, 1); got != 20 {
		t.Fatalf("λ = %d, want 20", got)
	}
	// A quiet sample is re-checked a second later with two sockets: here
	// four strangers between each of ours, eight across the gap of ≈1 s.
	nat := newFakeNAT("seq", natFilterAPDF)
	nat.next = 1005
	nat.noise = 4
	quiet := allocSamples(1000, 1001, 1002, 1003, 1004, 1005)
	now := time.Now()
	for i := range quiet {
		quiet[i].at = now.Add(time.Duration(i-5) * 10 * time.Millisecond)
	}
	if got := allocationRate(context.Background(), nat, testObsA, quiet, 1); got < 6 || got > 9 {
		t.Fatalf("quiet sample re-checked to λ = %d, want about 8", got)
	}
}

func TestSTUNRequestPaddedAndAnswersMatched(t *testing.T) {
	txid := p2pNewTxid()
	req := p2pSTUNRequest(txid)
	if len(req) < 44 || binary.BigEndian.Uint16(req[20:22]) != p2pSTUNPadAttr {
		t.Fatalf("request is %d bytes without the padding attribute first", len(req))
	}
	// A reply in the hub's format (internal/p2pstun AppendSuccess).
	mapped := netip.MustParseAddrPort("198.51.100.9:40001")
	reply := make([]byte, 32)
	binary.BigEndian.PutUint16(reply[0:2], 0x0101)
	binary.BigEndian.PutUint16(reply[2:4], 12)
	binary.BigEndian.PutUint32(reply[4:8], p2pSTUNCookie)
	copy(reply[8:20], txid[:])
	binary.BigEndian.PutUint16(reply[20:22], 0x0020)
	binary.BigEndian.PutUint16(reply[22:24], 8)
	reply[25] = 1
	binary.BigEndian.PutUint16(reply[26:28], mapped.Port()^0x2112)
	ip := mapped.Addr().As4()
	for i := range ip {
		reply[28+i] = ip[i] ^ reply[4+i]
	}
	if gotTx, got, ok := parseP2PSTUNResponse(reply); !ok || gotTx != txid || got != mapped {
		t.Fatalf("parsed %v %s %v", gotTx, got, ok)
	}

	var s p2pSTUN
	server := testObsB[1]
	ch, cancel, ok := s.expect(txid, server)
	if !ok {
		t.Fatal("expect refused")
	}
	defer cancel()
	other := testEndpoint(t, "203.0.113.50:3478")
	if s.handle(reply, other) {
		t.Fatal("an answer from the wrong observer port was consumed")
	}
	if !s.handle(reply, testEndpoint(t, server.String())) {
		t.Fatal("the expected answer was not consumed")
	}
	if got, ok := p2pSTUNWait(context.Background(), ch, time.Second); !ok || got != mapped {
		t.Fatalf("waiter got %s %v", got, ok)
	}
	wg := make([]byte, 148)
	wg[0] = 1
	if s.handle(wg, other) {
		t.Fatal("a WireGuard initiation was consumed")
	}
}

type testEP struct{ ap netip.AddrPort }

func (e testEP) ClearSrc()           {}
func (e testEP) SrcToString() string { return "" }
func (e testEP) DstToString() string { return e.ap.String() }
func (e testEP) DstToBytes() []byte  { b, _ := e.ap.MarshalBinary(); return b }
func (e testEP) DstIP() netip.Addr   { return e.ap.Addr() }
func (e testEP) SrcIP() netip.Addr   { return netip.Addr{} }

func testEndpoint(t *testing.T, s string) testEP {
	t.Helper()
	return testEP{netip.MustParseAddrPort(s)}
}

// phase2Client is a client whose coordinator messages are captured and
// whose network is a fakeNAT.
func phase2Client(t *testing.T, nat *fakeNAT) (*P2PClient, func() []*P2PMessage) {
	t.Helper()
	client := NewP2PClient(&Device{log: NewLogger(LogLevelSilent, "")})
	t.Cleanup(client.Close)
	var mu sync.Mutex
	var sent []*P2PMessage
	client.phase2.toServer = func(m *P2PMessage) {
		mu.Lock()
		sent = append(sent, m)
		mu.Unlock()
	}
	client.phase2.env = nat
	client.phase2.obsA = testObsA
	client.localAddr = net.UDPAddr{IP: net.IPv4(192, 168, 1, 20), Port: 51820}
	return client, func() []*P2PMessage {
		mu.Lock()
		defer mu.Unlock()
		out := sent
		sent = nil
		return out
	}
}

func subtypeCount(msgs []*P2PMessage, subtype uint8) int {
	n := 0
	for _, m := range msgs {
		if m.Subtype == subtype {
			n++
		}
	}
	return n
}

// Old hub, new client: today's hub never answers a NatReport, so the client
// sends one small caps query per epoch and nothing else new: no STUN, no
// probe request, no PunchOutcome.
func TestOldHubKeepsClientLegacy(t *testing.T) {
	nat := newFakeNAT("eim", natFilterAPDF)
	client, take := phase2Client(t, nat)
	client.handleRegisterAck(registerAck(7, testUDP("198.51.100.9:51820")))
	for i := 0; i < 5; i++ {
		client.phase2Tick()
	}
	sent := take()
	if n := subtypeCount(sent, P2PSubtypeNatReport); n != 1 {
		t.Fatalf("%d NatReports in one epoch to a silent hub, want 1", n)
	}
	for _, m := range sent {
		if m.Subtype == P2PSubtypeNatReport {
			r, ok := decodeNatReport(m.Payload)
			if !ok || r.Flags&natFlagCapsQuery == 0 || r.Probe != nil || r.Class != natV2Unknown {
				t.Fatalf("first report %+v, want a bare caps query", r)
			}
		}
		if m.Subtype > P2PSubtypePeerNames && m.Subtype != P2PSubtypeNatReport {
			t.Fatalf("subtype %d sent to an old hub", m.Subtype)
		}
	}
	client.reportPunchOutcome(5, &P2PSession{createdAt: time.Now()}, punchOutcomeDirect, punchStagePromoted, netip.AddrPort{})
	client.mu.Lock()
	client.startEpochLocked(time.Now(), "test")
	client.mu.Unlock()
	client.phase2Tick()
	client.phase2Tick()
	sent = take()
	if subtypeCount(sent, P2PSubtypeNatReport) != 1 || subtypeCount(sent, P2PSubtypePunchOutcome) != 0 {
		t.Fatalf("after a new epoch: %d NatReports, %d outcomes; want 1 and 0",
			subtypeCount(sent, P2PSubtypeNatReport), subtypeCount(sent, P2PSubtypePunchOutcome))
	}
	if len(nat.events) != 0 {
		t.Fatalf("probed the network against an old hub: %v", nat.events)
	}
}

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// New hub: HubCaps turns classification on; one NatReport per epoch, and
// PunchOutcome is reported.
func TestHubCapsStartsClassificationOncePerEpoch(t *testing.T) {
	nat := newFakeNAT("eim", natFilterADF)
	client, take := phase2Client(t, nat)
	client.handleRegisterAck(registerAck(7, testUDP("198.51.100.9:51820")))
	take()
	caps := &P2PMessage{Subtype: P2PSubtypeHubCaps, Payload: encodeHubCaps(hubCaps{
		Version: 1, Caps: p2pCapDecline | p2pCapOutcome | p2pCapFilterProbe, Observers: testObsB, PollIntervalS: 60})}
	client.HandleMessage(caps)
	var report natReport
	waitFor(t, "a classification report", func() bool {
		for _, m := range take() {
			if r, ok := decodeNatReport(m.Payload); ok && m.Subtype == P2PSubtypeNatReport && r.Flags&natFlagCapsQuery == 0 {
				report = r
				return true
			}
		}
		return false
	})
	if report.Class != natV2EIM || report.Filter != natFilterADF || report.Caps&p2pCapDecline == 0 || report.Epoch != 1 {
		t.Fatalf("report %+v", report)
	}
	if got := client.ObserverAddrs(); len(got) != 1 || got[0] != testObsB[0].Addr() {
		t.Fatalf("observer addresses for the exit-node bypass: %v", got)
	}
	client.HandleMessage(caps)
	client.phase2Tick()
	time.Sleep(50 * time.Millisecond)
	if n := subtypeCount(take(), P2PSubtypeNatReport); n != 0 {
		t.Fatalf("%d more reports in the same epoch", n)
	}

	session := &P2PSession{createdAt: time.Now().Add(-300 * time.Millisecond), ObservedAddr: testUDP("198.51.100.20:4000")}
	session.punchesSent.Store(9)
	session.peerFacing = testUDP("198.51.100.20:4100")
	client.reportPunchOutcome(12, session, punchOutcomeDirect, punchStagePromoted, netip.MustParseAddrPort("198.51.100.20:4100"))
	sent := take()
	if subtypeCount(sent, P2PSubtypePunchOutcome) != 1 {
		t.Fatal("no PunchOutcome")
	}
	o, ok := decodePunchOutcome(sent[0].Payload)
	if !ok || o.PeerID != 12 || o.PktsSent != 9 || o.SelfClass != natV2EIM || o.PathType != p2pPathPredicted ||
		o.PeerFacing != netip.MustParseAddrPort("198.51.100.20:4100") || o.ElapsedMs < 300 {
		t.Fatalf("outcome %+v", o)
	}
}

// A restarted hub (stateless binary swap) has lost the epoch's report: the
// client sends the same report again on the RegisterAck that shows the
// restart, without classifying again, and asks a hub that never answered
// once more. A plain re-register sends nothing new.
func TestHubRestartGetsReportAgain(t *testing.T) {
	nat := newFakeNAT("eim", natFilterADF)
	client, take := phase2Client(t, nat)
	observed := testUDP("198.51.100.9:51820")
	client.handleRegisterAck(registerAck(7, observed))
	take()
	client.HandleMessage(&P2PMessage{Subtype: P2PSubtypeHubCaps, Payload: encodeHubCaps(hubCaps{
		Version: 1, Caps: p2pCapDecline | p2pCapOutcome | p2pCapFilterProbe, Observers: testObsB, PollIntervalS: 60})})
	var first []byte
	waitFor(t, "a classification report", func() bool {
		for _, m := range take() {
			if r, ok := decodeNatReport(m.Payload); ok && m.Subtype == P2PSubtypeNatReport && r.Flags&natFlagCapsQuery == 0 {
				first = m.Payload
				return true
			}
		}
		return false
	})
	waitFor(t, "the classification to finish", func() bool {
		client.phase2.mu.Lock()
		defer client.phase2.mu.Unlock()
		return !client.phase2.classifying
	})
	probes := len(nat.events)

	reports := func() [][]byte {
		var out [][]byte
		for _, m := range take() {
			if m.Subtype == P2PSubtypeNatReport {
				out = append(out, m.Payload)
			}
		}
		return out
	}
	client.handleRegisterAck(registerAck(7, observed))
	if got := reports(); len(got) != 0 {
		t.Fatalf("%d reports on a plain re-register, want 0", len(got))
	}
	// Renumbered by the RegisterAck itself.
	client.handleRegisterAck(registerAck(3, observed))
	if got := reports(); len(got) != 1 || !bytes.Equal(got[0], first) {
		t.Fatalf("after a renumbering RegisterAck: %d reports, want the first one again", len(got))
	}
	// Same ID back by chance, but the peer list showed peers renumbered.
	client.mu.Lock()
	client.peers[40] = &DiscoveredPeer{ID: 40, PublicKey: NoisePublicKey{9}}
	client.peerKeyIndex[NoisePublicKey{9}] = 40
	client.mu.Unlock()
	client.handlePeerList(&P2PMessage{Payload: testPeerListPayloadWithKey(41, NoisePublicKey{9})})
	client.handleRegisterAck(registerAck(3, observed))
	if got := reports(); len(got) != 1 || !bytes.Equal(got[0], first) {
		t.Fatalf("after a peer-list renumbering: %d reports, want the first one again", len(got))
	}
	client.handleRegisterAck(registerAck(3, observed))
	if got := reports(); len(got) != 0 {
		t.Fatalf("%d reports on the next plain re-register, want 0", len(got))
	}
	time.Sleep(50 * time.Millisecond)
	if len(nat.events) != probes {
		t.Fatalf("classified again after a hub restart: %v", nat.events[probes:])
	}

	// A hub that never answered is asked once more after a restart.
	old, takeOld := phase2Client(t, newFakeNAT("eim", natFilterAPDF))
	old.handleRegisterAck(registerAck(7, observed))
	old.handleRegisterAck(registerAck(7, observed))
	if n := subtypeCount(takeOld(), P2PSubtypeNatReport); n != 1 {
		t.Fatalf("%d caps queries to a silent hub, want 1", n)
	}
	old.handleRegisterAck(registerAck(2, observed))
	if n := subtypeCount(takeOld(), P2PSubtypeNatReport); n != 1 {
		t.Fatalf("%d caps queries after a restart, want 1", n)
	}
}

// Classification is skipped (and reported unknown) when the observers
// would not leave on the physical path, and retried later.
func TestClassificationWaitsForObserverBypass(t *testing.T) {
	nat := newFakeNAT("eim", natFilterAPDF)
	client, take := phase2Client(t, nat)
	client.phase2.env = nil // the real gate path; this device's bind has no STUN hook
	client.SetObserverBypass(func([]netip.Addr) bool { return false })
	client.handleRegisterAck(registerAck(7, testUDP("198.51.100.9:51820")))
	client.HandleMessage(&P2PMessage{Subtype: P2PSubtypeHubCaps, Payload: encodeHubCaps(hubCaps{Version: 1, Caps: p2pCapOutcome, Observers: testObsB})})
	var report natReport
	waitFor(t, "an unknown report", func() bool {
		for _, m := range take() {
			if r, ok := decodeNatReport(m.Payload); ok && r.Flags&natFlagCapsQuery == 0 {
				report = r
				return true
			}
		}
		return false
	})
	if report.Class != natV2Unknown || report.Filter != natFilterUnknown {
		t.Fatalf("gated report %+v", report)
	}
	client.phase2.mu.Lock()
	gated := !client.phase2.gatedAt.IsZero()
	client.phase2.mu.Unlock()
	if !gated {
		t.Fatal("gated epoch not marked for a retry")
	}
	if len(nat.events) != 0 {
		t.Fatal("probed although gated")
	}
	// A retry that is still gated sends nothing more in this epoch.
	client.phase2.mu.Lock()
	client.phase2.gatedAt = time.Now().Add(-p2pClassifyGatedRetry)
	client.phase2.mu.Unlock()
	client.phase2Tick()
	waitFor(t, "the gated retry", func() bool {
		client.phase2.mu.Lock()
		defer client.phase2.mu.Unlock()
		return !client.phase2.classifying && time.Since(client.phase2.gatedAt) < time.Minute
	})
	if n := subtypeCount(take(), P2PSubtypeNatReport); n != 0 {
		t.Fatalf("a still-gated retry sent %d more reports", n)
	}
}

// A PunchDecline ends the waiting attempt like the legacy empty relay and
// holds the pair; the empty relay that follows does not count twice.
func TestPunchDeclineHoldsPair(t *testing.T) {
	client := newPhase1Client(t)
	key := testPublicKey(0x51)
	client.peers[44] = &DiscoveredPeer{ID: 44, PublicKey: key, P2PCapable: true, State: P2PStateTrying}
	client.attemptGates[44] = new(atomic.Int64)
	client.HandleMessage(&P2PMessage{Subtype: P2PSubtypePunchDecline, TargetID: 44,
		Payload: encodePunchDecline(punchDecline{Version: 1, TargetID: 44, Reason: punchDeclineACL, RetryAfterS: 300})})
	peer := client.peers[44]
	if peer.State != P2PStateFailed || peer.declines != 1 || peer.PunchAttempts != 0 {
		t.Fatalf("state %v declines %d attempts %d", peer.State, peer.declines, peer.PunchAttempts)
	}
	client.handlePunchRelay(&P2PMessage{Subtype: P2PSubtypePunchRelay, TargetID: 44})
	if peer.declines != 1 {
		t.Fatalf("the empty relay counted the decline again: %d", peer.declines)
	}
	if gate := time.Unix(0, client.attemptGates[44].Load()); gate.Before(time.Now().Add(299 * time.Second)) {
		t.Fatalf("retry gate %v is before the 300 s hold", gate)
	}
	// Garbage changes nothing.
	client.HandleMessage(&P2PMessage{Subtype: P2PSubtypePunchDecline, TargetID: 44, Payload: []byte{1}})
	client.HandleMessage(&P2PMessage{Subtype: P2PSubtypeHubCaps, Payload: []byte{1, 0}})
	if client.phase2.caps != nil {
		t.Fatal("a malformed HubCaps was accepted")
	}
}

// Messages this client does not know (later phases) change no state.
func TestUnknownSubtypesChangeNothing(t *testing.T) {
	client := newPhase1Client(t)
	client.peers[44] = &DiscoveredPeer{ID: 44, PublicKey: testPublicKey(0x52), State: P2PStateDiscovered}
	for _, subtype := range []uint8{11, 14, 15, 16, 17, 18, 200} {
		client.HandleMessage(&P2PMessage{Subtype: subtype, TargetID: 44, Payload: []byte{1, 2, 3, 4, 5, 6, 7, 8}})
	}
	if peer := client.peers[44]; peer.State != P2PStateDiscovered || client.myID != 0 || client.phase2.caps != nil {
		t.Fatalf("state changed: %+v", peer)
	}
}

// The wire format is pinned: the hub's coordinator_phase2_test.go checks the
// same bytes against its copy of the encoders, so the copies cannot drift.
var phase2Golden = map[string]string{
	"capsQuery": "01000000420700040000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010800",
	"report":    "0100000042025a010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010000",
	"probe":     "01000000420700040000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010100010f010102030405060708090a0b0c0000",
	"outcome":   "010000000000000000000003e90203ff01f4001402070000000000000000000000000000000000000000",
	"hubcaps":   "01000001420300000000000000000000ffffcb0071320d9600000000000000000000ffffcb0071320d9700000000000000000000ffffcb0071320d98003c20010004000000",
	"decline":   "010000004d01012c",
}

func TestPhase2WireGolden(t *testing.T) {
	caps := uint32(p2pPhase2Caps)
	enc := map[string][]byte{
		"capsQuery": encodeNatReport(natReport{Caps: caps, Class: natV2Unknown, Filter: natFilterUnknown, Epoch: 1, Flags: natFlagCapsQuery}),
		"report":    encodeNatReport(natReport{Caps: caps, Class: natV2EIM, Confidence: 90, Filter: natFilterADF, Epoch: 1}),
		"probe": encodeNatReport(natReport{Caps: caps, Class: natV2Unknown, Filter: natFilterUnknown, Epoch: 1, Flags: natFlagFilterProbe,
			Probe: &natProbeRequest{Observer: 1, Txid: [12]byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}}}),
		"outcome": encodePunchOutcome(punchOutcome{PeerID: 1001, Outcome: punchOutcomeRelay, Stage: punchStageAttempted, PathType: p2pPathTypeNone,
			ElapsedMs: 500, PktsSent: 20, SelfClass: natV2EIM, PeerClass: natV2Unknown}),
		"hubcaps": encodeHubCaps(hubCaps{Caps: caps | p2pCapFilterProbe, Observers: testObsB,
			PollIntervalS: 60, MaxN: 32, MaxK: 256, HourlyProbes: 1024}),
		"decline": encodePunchDecline(punchDecline{TargetID: 77, Reason: punchDeclineACL, RetryAfterS: 300}),
	}
	for name, want := range phase2Golden {
		if got := hex.EncodeToString(enc[name]); got != want {
			t.Fatalf("%s encodes as\n%s\nwant\n%s", name, got, want)
		}
	}
}
