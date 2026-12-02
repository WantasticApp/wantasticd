package device

import (
	"fmt"
	"math/rand"
	"net"
	"sync/atomic"
	"testing"
	"time"
)

func udp(s string) net.UDPAddr {
	addr, err := net.ResolveUDPAddr("udp", s)
	if err != nil {
		panic(err)
	}
	return normalizeUDPAddr(*addr)
}

func TestClassifyNAT(t *testing.T) {
	for _, tc := range []struct {
		name       string
		observed   string
		local      string
		candidates []string
		want       natClass
	}{
		{"no observation", "", "192.168.1.2:51820", nil, natClassUnknown},
		{"public interface", "198.51.100.7:51820", "198.51.100.7:51820", nil, natClassPublic},
		{"port kept", "198.51.100.7:51820", "192.168.1.2:51820", nil, natClassPreserving},
		{"port rewritten (CGNAT)", "198.51.100.7:40123", "10.42.0.9:51820", nil, natClassRewriting},
		{"router port mapping", "198.51.100.7:40123", "192.168.1.2:51820",
			[]string{"198.51.100.7:40123", "198.51.100.7:51820"}, natClassMapped},
		{"listen port from IPv6 candidate", "198.51.100.7:40123", "",
			[]string{"198.51.100.7:40123", "[2408:8207::1]:51820"}, natClassRewriting},
		{"no listen port", "198.51.100.7:40123", "", nil, natClassUnknown},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var observed, local net.UDPAddr
			if tc.observed != "" {
				observed = udp(tc.observed)
			}
			if tc.local != "" {
				local = udp(tc.local)
			}
			var candidates []net.UDPAddr
			for _, c := range tc.candidates {
				candidates = append(candidates, udp(c))
			}
			if got := classifyNAT(observed, local, candidates); got != tc.want {
				t.Fatalf("classifyNAT = %s, want %s", got, tc.want)
			}
		})
	}
}

func TestSprayPortsIsBoundedAndNearestFirst(t *testing.T) {
	base := udp("198.51.100.7:40000")
	exclude := []net.UDPAddr{udp("198.51.100.7:40001")}
	got := sprayPorts(base, p2pSprayFirstPorts, p2pSprayFirstPorts/4, exclude)
	if len(got) != p2pSprayFirstPorts {
		t.Fatalf("spray has %d ports, want %d", len(got), p2pSprayFirstPorts)
	}
	if got[0].Port != 39999 || got[1].Port != 40002 {
		t.Fatalf("spray does not start next to the observed port: %v %v", got[0], got[1])
	}
	below := 0
	seen := map[int]bool{}
	for _, addr := range got {
		if !addr.IP.Equal(base.IP) || addr.Port == 40000 || addr.Port == 40001 || seen[addr.Port] {
			t.Fatalf("bad spray target %v", addr)
		}
		seen[addr.Port] = true
		if addr.Port < 40000 {
			below++
		}
	}
	if below != p2pSprayFirstPorts/4 {
		t.Fatalf("%d ports below the observed one, want %d", below, p2pSprayFirstPorts/4)
	}

	// Near the bottom of the range no privileged port is sprayed.
	for _, addr := range sprayPorts(udp("198.51.100.7:1030"), p2pSprayPorts, p2pSprayPorts/2, nil) {
		if addr.Port < p2pSprayMinPort {
			t.Fatalf("sprayed privileged port %d", addr.Port)
		}
	}
}

func TestPunchSprayPacing(t *testing.T) {
	var limiter atomic.Bool
	start := time.Unix(1000, 0)
	s := newPunchSpray(70, 2, start, &limiter)
	// The easy side speaks first: its spray starts with the attempt.
	if p2pSprayDelay != 0 {
		t.Fatalf("spray delayed by %s", p2pSprayDelay)
	}
	now := start
	var sent int
	for i := 0; i < 3; i++ {
		lo, hi := s.step(now, false)
		if hi-lo > p2pSprayPerRound {
			t.Fatalf("round sent %d spray packets", hi-lo)
		}
		sent += hi - lo
	}
	if sent != 70 || limiter.Load() {
		t.Fatalf("first sweep sent %d, limiter held=%v", sent, limiter.Load())
	}
	if lo, hi := s.step(now.Add(time.Second), false); hi != lo {
		t.Fatalf("second sweep started before p2pSprayInterval")
	}

	// Another spray holding the limiter defers this one.
	limiter.Store(true)
	if lo, hi := s.step(now.Add(p2pSprayInterval), false); hi != lo {
		t.Fatalf("spray ran while another one held the limiter")
	}
	limiter.Store(false)
	if _, hi := s.step(now.Add(p2pSprayInterval), false); hi == 0 {
		t.Fatalf("second sweep did not start")
	}
	// A promotion stops the spray and frees the limiter.
	if lo, hi := s.step(now.Add(p2pSprayInterval), true); hi != lo || limiter.Load() {
		t.Fatalf("spray continued after the peer answered")
	}
	if lo, hi := s.step(now.Add(time.Minute), false); hi != lo {
		t.Fatalf("spray resumed after promotion")
	}
}

func TestBuildPunchTargetsPutsIPv6FirstWithoutPrediction(t *testing.T) {
	session := &P2PSession{
		ObservedAddr: udp("198.51.100.7:40000"),
		LocalAddr:    udp("10.42.0.9:51820"),
		CandidateAddrs: []net.UDPAddr{
			udp("198.51.100.7:40000"), udp("10.42.0.9:51820"), udp("[2408:8207::1]:51820"),
		},
		AssignedIP: net.IPv4(10, 255, 0, 2).To4(),
	}
	targets := buildPunchTargets(session, true)
	if targets[0].String() != "[2408:8207::1]:51820" {
		t.Fatalf("IPv6 is not punched first: %v", targets)
	}
	for _, target := range targets[1:] {
		if target.IP.To4() == nil {
			t.Fatalf("port prediction on IPv6: %v", targets)
		}
	}
	// IPv6, the two IPv4 bases and 12 predictions around the public one.
	if len(targets) != 1+2+12 {
		t.Fatalf("%d targets: %v", len(targets), targets)
	}
	if plain := buildPunchTargets(session, false); len(plain) != 3 {
		t.Fatalf("targets without prediction = %v", plain)
	}
}

func TestFilterLocalCandidatesIPv6AndPPPoE(t *testing.T) {
	skipPPP := p2pSkipPPP
	t.Cleanup(func() { p2pSkipPPP = skipPPP })
	ifaces := []p2pLocalInterface{
		// OpenWrt on PPPoE broadband: CGNAT IPv4, global IPv6 on the WAN.
		{name: "pppoe-wan", flags: net.FlagUp, ips: []net.IP{net.ParseIP("100.70.1.2"), net.ParseIP("2408:8207::1")}},
		{name: "br-lan", flags: net.FlagUp, ips: []net.IP{
			net.ParseIP("192.168.1.1"), net.ParseIP("fd12::1"), net.ParseIP("2408:8207:1::1"),
		}},
		// Android 464XLAT.
		{name: "v4-rmnet_data0", flags: net.FlagUp, ips: []net.IP{net.ParseIP("192.0.0.4")}},
	}
	names := func(addrs []net.UDPAddr) []string {
		var out []string
		for _, a := range addrs {
			out = append(out, a.String())
		}
		return out
	}

	p2pSkipPPP = false // Linux
	got := names(filterLocalCandidates(net.ParseIP("100.70.1.2").To4(), net.ParseIP("2408:8207::1"), ifaces, "wantastic", 51820))
	want := []string{"192.168.1.1:51820", "[2408:8207::1]:51820", "[2408:8207:1::1]:51820"}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("linux candidates = %v, want %v", got, want)
	}

	// Unique-local addresses only take a slot no global address wants.
	p2pSkipPPP = true // macOS/Windows: ppp is a VPN
	got = names(filterLocalCandidates(nil, nil, ifaces, "wantastic", 51820))
	want = []string{"192.168.1.1:51820", "[2408:8207:1::1]:51820", "[fd12::1]:51820"}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("candidates = %v, want %v", got, want)
	}
}

func TestDirectKeepaliveDue(t *testing.T) {
	peer := &DiscoveredPeer{}
	now := time.Unix(1000, 0)
	if directKeepaliveDue(peer, 100, now) {
		t.Fatal("keepalive on first observation")
	}
	if directKeepaliveDue(peer, 100, now.Add(p2pDirectKeepalive-time.Second)) {
		t.Fatal("keepalive before the interval")
	}
	if !directKeepaliveDue(peer, 100, now.Add(p2pDirectKeepalive)) {
		t.Fatal("no keepalive after the interval without sending")
	}
	// Received traffic does not matter; only what this side sent does.
	if directKeepaliveDue(peer, 200, now.Add(2*p2pDirectKeepalive)) {
		t.Fatal("keepalive although this side just sent")
	}
}

// --- NAT simulation ---------------------------------------------------------

type simFilter int

const (
	filterEndpointIndependent simFilter = iota // full cone
	filterAddress                              // restricted cone
	filterAddressPort                          // port-restricted cone, stateful firewall
)

// simNAT is a NAT (or, with preserve and no translation, a stateful IPv6
// firewall) in front of one WireGuard socket.
type simNAT struct {
	ip       net.IP
	edm      bool // endpoint-dependent mapping ("symmetric")
	filter   simFilter
	preserve bool // a new mapping keeps the internal port when free
	alloc    func() int
	// poison: after dropping an unsolicited packet from a source, the NAT
	// gives later outbound packets to that source a fresh mapping, so the
	// filter never opens for it on the shared one (seen on home routers in
	// the CGNAT lab: the hard side speaking first fails 0/N).
	poison      bool
	unsolicited map[string]bool

	mappings map[string]int
	ports    map[int]bool
	inside   map[int]int // external port -> port on the next inner layer
	sent     map[string]bool
}

func newSimNAT(ip string, edm bool, filter simFilter, preserve bool, alloc func() int) *simNAT {
	return &simNAT{
		ip: net.ParseIP(ip), edm: edm, filter: filter, preserve: preserve, alloc: alloc,
		mappings: map[string]int{}, ports: map[int]bool{}, inside: map[int]int{}, sent: map[string]bool{},
		unsolicited: map[string]bool{},
	}
}

func (n *simNAT) out(internalPort int, dst net.UDPAddr) net.UDPAddr {
	key := "*"
	if n.edm {
		key = dst.String()
	} else if n.poison && n.unsolicited[dst.String()] {
		key = "poisoned|" + dst.String()
	}
	port, ok := n.mappings[key]
	if !ok {
		if n.preserve && !n.ports[internalPort] {
			port = internalPort
		} else {
			for port = n.alloc(); n.ports[port]; port = n.alloc() {
			}
		}
		n.mappings[key] = port
		n.ports[port] = true
		n.inside[port] = internalPort
	}
	n.sent[fmt.Sprintf("%d|%s", port, dst.String())] = true
	n.sent[fmt.Sprintf("%d|%s", port, dst.IP)] = true
	return net.UDPAddr{IP: n.ip, Port: port}
}

func (n *simNAT) in(src, dst net.UDPAddr) bool {
	if !dst.IP.Equal(n.ip) || !n.ports[dst.Port] {
		return false
	}
	pass := true
	switch n.filter {
	case filterAddress:
		pass = n.sent[fmt.Sprintf("%d|%s", dst.Port, src.IP)]
	case filterAddressPort:
		pass = n.sent[fmt.Sprintf("%d|%s", dst.Port, src.String())]
	}
	if !pass {
		n.unsolicited[src.String()] = true
	}
	return pass
}

func sequentialPorts(start, step int) func() int {
	next := start
	return func() int { p := next; next += step; return p }
}

func randomPorts(seed int64, lo, hi int) func() int {
	r := rand.New(rand.NewSource(seed))
	return func() int { return lo + r.Intn(hi-lo) }
}

type simSide struct {
	listen           int
	lan              string
	v4, v6           *simNAT
	v4Layers         []*simNAT // inner to outer, when behind more than one NAT
	directUDPBlocked bool      // hub UDP works; direct peer UDP is filtered
	observed         net.UDPAddr
	sent             int
}

var simHub = udp("203.0.113.1:51820")

// connect maps the side's WireGuard socket to the coordinator, then lets
// background traffic take background new mappings.
func (s *simSide) connect(background int) {
	s.observed, _ = s.egress(simHub)
	for i := 0; i < background; i++ {
		s.egress(net.UDPAddr{IP: net.IPv4(198, 18, byte(i>>8), byte(i)), Port: 443})
	}
}

func (s *simSide) local() net.UDPAddr {
	return udp(fmt.Sprintf("%s:%d", s.lan, s.listen))
}

func (s *simSide) candidates() []net.UDPAddr {
	out := []net.UDPAddr{s.local()}
	if s.v6 != nil {
		out = append(out, net.UDPAddr{IP: s.v6.ip, Port: s.listen})
	}
	return out
}

// sessionAbout is the session the coordinator's relay about s creates.
func (s *simSide) sessionAbout() *P2PSession {
	return &P2PSession{
		ObservedAddr:   s.observed,
		LocalAddr:      s.local(),
		CandidateAddrs: append([]net.UDPAddr{s.observed}, s.candidates()...),
		AssignedIP:     net.IPv4(10, 255, 0, 9).To4(),
	}
}

func (s *simSide) selfNAT() natClass {
	return classifyNAT(s.observed, s.local(), s.candidates())
}

func (s *simSide) layers(dst net.UDPAddr) []*simNAT {
	if dst.IP.To4() == nil {
		if s.v6 == nil {
			return nil
		}
		return []*simNAT{s.v6}
	}
	if len(s.v4Layers) > 0 {
		return s.v4Layers
	}
	return []*simNAT{s.v4}
}

func (s *simSide) egress(dst net.UDPAddr) (net.UDPAddr, bool) {
	if s.directUDPBlocked && dst.String() != simHub.String() {
		return net.UDPAddr{}, false
	}
	port := s.listen
	var src net.UDPAddr
	for _, layer := range s.layers(dst) {
		if layer == nil {
			return net.UDPAddr{}, false
		}
		src = layer.out(port, dst)
		port = src.Port
	}
	return src, true
}

func (s *simSide) ingress(src, dst net.UDPAddr) bool {
	if s.directUDPBlocked {
		return false
	}
	layers := s.layers(dst)
	for i := len(layers) - 1; i >= 0; i-- {
		layer := layers[i]
		if !layer.in(src, dst) {
			return false
		}
		if i > 0 {
			dst = net.UDPAddr{IP: layers[i-1].ip, Port: layer.inside[dst.Port]}
		}
	}
	return true
}

// punch sends one punch from x to dst; when it reaches y, y answers at its
// source as HandlePunch does. It reports whether that answer reached x.
func punch(x, y *simSide, dst net.UDPAddr) bool {
	x.sent++
	src, ok := x.egress(dst)
	if !ok || !y.ingress(src, dst) {
		return false
	}
	reply, ok := y.egress(src)
	if !ok {
		return false
	}
	return x.ingress(reply, src)
}

// simulatePunch runs both sides' plans as holePunch does, for one punch
// timeout: each side's own round schedule (with a hard side's held-back
// reflexive round), the first-round target limit, prediction pacing, the
// spray scheduler and the per-agent send bucket. A send that waits for the
// bucket happens later than its round, in order. It returns the family of
// the first working path ("" when none).
func simulatePunch(a, b *simSide, planA, planB punchPlan) string {
	var limA, limB atomic.Bool
	start := time.Unix(1000, 0)
	type send struct {
		at  time.Time
		dst net.UDPAddr
	}
	type side struct {
		x, y           *simSide
		plan           punchPlan
		spray          *punchSpray
		schedule       []time.Duration
		held           []bool
		round          int
		bucket         p2pSendBucket
		nextPrediction time.Time
		queue          []send
	}
	newSide := func(x, y *simSide, plan punchPlan, limiter *atomic.Bool) *side {
		s := &side{x: x, y: y, plan: plan, schedule: punchSchedule(plan.reflexiveDelay), nextPrediction: start,
			spray: newPunchSpray(len(plan.spray), plan.sweeps, start, limiter)}
		if plan.reflexiveDelay > 0 {
			for _, target := range plan.targets {
				s.held = append(s.held, p2pIsPublicIPv4(target))
			}
		}
		return s
	}
	sides := []*side{newSide(a, b, planA, &limA), newSide(b, a, planB, &limB)}
	deadline := start.Add(p2pPunchTimeout)
	var due []int
	for {
		// The next event is the earliest queued send or round, either side.
		var next *side
		var nextAt time.Time
		for _, s := range sides {
			at := start.Add(punchRoundOffset(s.schedule, s.round))
			if len(s.queue) > 0 && s.queue[0].at.Before(at) {
				at = s.queue[0].at
			}
			if next == nil || at.Before(nextAt) {
				next, nextAt = s, at
			}
		}
		if !nextAt.Before(deadline) {
			return ""
		}
		s := next
		if len(s.queue) > 0 && !nextAt.Before(s.queue[0].at) {
			dst := s.queue[0].dst
			s.queue = s.queue[1:]
			if punch(s.x, s.y, dst) {
				if dst.IP.To4() == nil {
					return "ipv6"
				}
				return "ipv4"
			}
			continue
		}
		now := nextAt
		primary := min(s.plan.primaryCount, len(s.plan.targets))
		if primary <= 0 {
			primary = len(s.plan.targets)
		}
		elapsed := now.Sub(start)
		predict := primary < len(s.plan.targets) && !now.Before(s.nextPrediction) && elapsed >= s.plan.reflexiveDelay
		if predict {
			s.nextPrediction = now.Add(p2pPredictionInterval)
		}
		due = punchRoundTargets(due[:0], s.round, elapsed, len(s.plan.targets), primary, predict, s.held, s.plan.reflexiveDelay)
		dsts := make([]net.UDPAddr, 0, len(due))
		for _, i := range due {
			dsts = append(dsts, s.plan.targets[i])
		}
		lo, hi := s.spray.step(now, false)
		dsts = append(dsts, s.plan.spray[lo:hi]...)
		at := now
		if len(s.queue) > 0 {
			at = s.queue[len(s.queue)-1].at
		}
		for _, dst := range dsts {
			if wait := s.bucket.reserve(now); now.Add(wait).After(at) {
				at = now.Add(wait)
			}
			s.queue = append(s.queue, send{at: at, dst: dst})
		}
		s.round++
	}
}

// publicHost has the public address on its interface, behind a stateful
// firewall that filters by address and port.
func publicHost(ip string) *simSide {
	return &simSide{listen: 51820, lan: ip,
		v4: newSimNAT(ip, false, filterAddressPort, true, randomPorts(8, 1024, 65535))}
}

func homeRouter(ip string) *simSide {
	return &simSide{listen: 51820, lan: "192.168.1.20",
		v4: newSimNAT(ip, false, filterAddressPort, true, randomPorts(7, 1024, 65535))}
}

func carrierNAT(ip string, edm bool, alloc func() int) *simSide {
	return &simSide{listen: 51820, lan: "10.42.0.9",
		v4: newSimNAT(ip, edm, filterAddressPort, false, alloc)}
}

func withIPv6(s *simSide, ip string) *simSide {
	s.v6 = newSimNAT(ip, false, filterAddressPort, true, nil)
	return s
}

func nestedHomeRouter(publicIP string, depth int) *simSide {
	internalIPs := []string{"192.168.1.1", "100.70.1.1"}
	layers := make([]*simNAT, 0, depth)
	for i := 0; i < depth-1; i++ {
		layers = append(layers, newSimNAT(internalIPs[i], false, filterAddressPort, true, sequentialPorts(40000+i*1000, 1)))
	}
	layers = append(layers, newSimNAT(publicIP, false, filterAddressPort, true, sequentialPorts(50000, 1)))
	return &simSide{listen: 51820, lan: "10.0.0.2", v4Layers: layers}
}

// These cases compose actual mapping and reverse-filter decisions at every
// layer. The encrypted WireGuard handshake is exercised by TestP2PE2E*;
// this model tests whether its authenticated punch packets can reach a peer.
func TestPunchStrategyNestedNATAndVPNOverlay(t *testing.T) {
	for _, tc := range []struct {
		name string
		a, b func() *simSide
		want string
	}{
		{"double NAT vs triple NAT, endpoint-independent", func() *simSide {
			return nestedHomeRouter("198.51.100.7", 2)
		}, func() *simSide { return nestedHomeRouter("203.0.113.50", 3) }, "ipv4"},
		{"double endpoint-dependent NAT vs triple endpoint-dependent NAT", func() *simSide {
			s := nestedHomeRouter("198.51.100.7", 2)
			for i, layer := range s.v4Layers {
				layer.edm, layer.preserve, layer.alloc = true, false, randomPorts(int64(i+11), 1024, 65535)
			}
			return s
		}, func() *simSide {
			s := nestedHomeRouter("203.0.113.50", 3)
			for i, layer := range s.v4Layers {
				layer.edm, layer.preserve, layer.alloc = true, false, randomPorts(int64(i+21), 1024, 65535)
			}
			return s
		}, ""},
		{"full-tunnel VPN egress with public gateway", func() *simSide {
			s := homeRouter("198.51.100.7")
			s.lan = "10.8.0.2" // VPN overlay source, distinct from public egress
			return s
		}, func() *simSide { return homeRouter("203.0.113.50") }, "ipv4"},
		{"hub UDP allowed but direct UDP blocked", func() *simSide {
			s := nestedHomeRouter("198.51.100.7", 2)
			s.directUDPBlocked = true
			return s
		}, func() *simSide { return homeRouter("203.0.113.50") }, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a, b := tc.a(), tc.b()
			a.connect(0)
			b.connect(0)
			if !a.observed.IP.IsGlobalUnicast() || !b.observed.IP.IsGlobalUnicast() {
				t.Fatalf("hub did not observe public egress: %v %v", a.observed, b.observed)
			}
			planA := planPunch(b.sessionAbout(), a.selfNAT(), 0)
			planB := planPunch(a.sessionAbout(), b.selfNAT(), 0)
			if got := simulatePunch(a, b, planA, planB); got != tc.want {
				t.Fatalf("direct path = %q, want %q (observed %v %v, NAT %s %s)",
					got, tc.want, a.observed, b.observed, a.selfNAT(), b.selfNAT())
			}
		})
	}
}

func TestVPNOverlayCandidateDoesNotHidePhysicalPath(t *testing.T) {
	ifaces := []p2pLocalInterface{
		{name: "wg0", flags: net.FlagUp, ips: []net.IP{net.ParseIP("10.8.0.2")}},
		{name: "eth0", flags: net.FlagUp, ips: []net.IP{net.ParseIP("192.168.1.20"), net.ParseIP("2001:db8::20")}},
	}
	got := filterLocalCandidates(net.ParseIP("10.8.0.2"), net.ParseIP("2001:db8::20"), ifaces, "wantastic0", 51820)
	if len(got) != 2 || got[0].String() != "192.168.1.20:51820" || got[1].String() != "[2001:db8::20]:51820" {
		t.Fatalf("VPN overlay displaced physical LAN/IPv6 candidates: %v", got)
	}
}

// TestPunchStrategyAgainstSimulatedNATs shows which pairs get a direct path
// with the strategy (and which the previous fixed target list missed).
func TestPunchStrategyAgainstSimulatedNATs(t *testing.T) {
	for _, tc := range []struct {
		name       string
		a, b       func() *simSide
		background int // mappings b's NAT made after its coordinator mapping
		attempt    int
		want       string // path the strategy finds
		legacy     string // path the previous target list found
	}{
		{
			name:       "public host vs CGNAT symmetric sequential",
			a:          func() *simSide { return publicHost("198.51.100.7") },
			b:          func() *simSide { return carrierNAT("112.96.1.1", true, sequentialPorts(30000, 1)) },
			background: 40,
			want:       "ipv4", legacy: "",
		},
		{
			name:       "home router vs CGNAT symmetric sequential, near the observed port",
			a:          func() *simSide { return homeRouter("198.51.100.7") },
			b:          func() *simSide { return carrierNAT("112.96.1.1", true, sequentialPorts(30000, 1)) },
			background: 10,
			want:       "ipv4", legacy: "",
		},
		{
			// A port-preserving side sprays at most p2pSprayPreservingPorts:
			// one reflector cannot show that its NAT maps independently of
			// the destination, and if it does not, each sprayed port costs
			// a carrier mapping. 40 allocations away is out of its reach.
			name:       "home router vs CGNAT symmetric sequential, far from the observed port (relay)",
			a:          func() *simSide { return homeRouter("198.51.100.7") },
			b:          func() *simSide { return carrierNAT("112.96.1.1", true, sequentialPorts(30000, 1)) },
			background: 40,
			want:       "", legacy: "",
		},
		{
			name:       "public host vs CGNAT symmetric random in a 128-port block, retry",
			a:          func() *simSide { return publicHost("198.51.100.7") },
			b:          func() *simSide { return carrierNAT("112.96.1.1", true, randomPorts(3, 30080, 30208)) },
			background: 20, attempt: 1,
			want: "ipv4", legacy: "",
		},
		{
			name:   "home router vs CGNAT cone with a rewritten port (NAT3)",
			a:      func() *simSide { return homeRouter("198.51.100.7") },
			b:      func() *simSide { return carrierNAT("112.96.1.1", false, randomPorts(5, 1024, 65535)) },
			want:   "ipv4",
			legacy: "ipv4",
		},
		{
			name: "two symmetric CGNATs with IPv6",
			a: func() *simSide {
				return withIPv6(carrierNAT("112.96.1.1", true, randomPorts(1, 1024, 65535)), "2408:8207::1")
			},
			b: func() *simSide {
				return withIPv6(carrierNAT("117.136.2.2", true, randomPorts(2, 1024, 65535)), "2409:8a00::2")
			},
			want: "ipv6", legacy: "ipv6",
		},
		{
			name: "two symmetric CGNATs, IPv4 only (relay)",
			a:    func() *simSide { return carrierNAT("112.96.1.1", true, randomPorts(1, 1024, 65535)) },
			b:    func() *simSide { return carrierNAT("117.136.2.2", true, randomPorts(2, 1024, 65535)) },
			want: "", legacy: "",
		},
		{
			name: "home router vs CGNAT symmetric random over the whole range (relay)",
			a:    func() *simSide { return homeRouter("198.51.100.7") },
			b:    func() *simSide { return carrierNAT("112.96.1.1", true, randomPorts(9, 1024, 65535)) },
			want: "", legacy: "",
		},
		{
			name: "two home routers",
			a:    func() *simSide { return homeRouter("198.51.100.7") },
			b: func() *simSide {
				s := homeRouter("203.0.113.50")
				s.lan = "192.168.0.5"
				return s
			},
			want: "ipv4", legacy: "ipv4",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			run := func(legacy bool) (string, *simSide, *simSide, punchPlan, punchPlan) {
				a, b := tc.a(), tc.b()
				a.connect(0)
				b.connect(tc.background)
				var planA, planB punchPlan
				if legacy {
					planA = punchPlan{targets: buildPunchTargets(b.sessionAbout(), true)}
					planB = punchPlan{targets: buildPunchTargets(a.sessionAbout(), true)}
				} else {
					planA = planPunch(b.sessionAbout(), a.selfNAT(), tc.attempt)
					planB = planPunch(a.sessionAbout(), b.selfNAT(), tc.attempt)
				}
				return simulatePunch(a, b, planA, planB), a, b, planA, planB
			}
			got, a, b, planA, planB := run(false)
			if got != tc.want {
				t.Fatalf("strategy path = %q, want %q (a=%s/%s spray=%d, b=%s/%s spray=%d)",
					got, tc.want, planA.self, planA.peer, len(planA.spray), planB.self, planB.peer, len(planB.spray))
			}
			if legacy, _, _, _, _ := run(true); legacy != tc.legacy {
				t.Fatalf("previous target list path = %q, want %q", legacy, tc.legacy)
			}
			// Bounded: a port-rewriting side never sprays (each packet
			// would cost it a carrier port), and no side sends more than
			// its rounds of plain targets plus the bounded sweeps.
			for _, p := range []punchPlan{planA, planB} {
				if len(p.spray) > 0 && !p.self.stableSource() {
					t.Fatalf("%s side sprays", p.self)
				}
				if len(p.spray) > p2pSprayPorts || p.sweeps > p2pSpraySweeps {
					t.Fatalf("spray %d ports x %d sweeps exceeds bounds", len(p.spray), p.sweeps)
				}
				if p.self == natClassPreserving && len(p.spray) > p2pSprayPreservingPorts {
					t.Fatalf("port-preserving side sprays %d ports", len(p.spray))
				}
			}
			rounds := len(punchSchedule(p2pHardSideDelay)) + int(p2pPunchTimeout/p2pLateRoundInterval)
			for _, s := range []*simSide{a, b} {
				if limit := rounds*(1+p2pMaxPredictedTargets+2) + p2pSpraySweeps*p2pSprayPorts; s.sent > limit {
					t.Fatalf("side sent %d punches, more than %d", s.sent, limit)
				}
			}
		})
	}
}

// The CGNAT lab's ordering finding: against a home router that poisons a
// flow once it dropped an unsolicited packet from it, the hard side's first
// packet must arrive after the easy side's spray opened the filter. The
// previous order (hard side at once, easy side's spray later) fails.
func TestEasySideSpeaksFirstAgainstPoisoningRouter(t *testing.T) {
	run := func(hardFirst bool) string {
		easy := homeRouter("198.51.100.7")
		easy.v4.poison = true
		hard := carrierNAT("112.96.1.1", true, sequentialPorts(30000, 1))
		easy.connect(0)
		hard.connect(5)
		planEasy := planPunch(hard.sessionAbout(), easy.selfNAT(), 0)
		planHard := planPunch(easy.sessionAbout(), hard.selfNAT(), 0)
		if planHard.reflexiveDelay != p2pHardSideDelay || planEasy.reflexiveDelay != 0 || len(planEasy.spray) == 0 {
			t.Fatalf("roles: hard delay=%s easy delay=%s spray=%d", planHard.reflexiveDelay, planEasy.reflexiveDelay, len(planEasy.spray))
		}
		if hardFirst {
			planHard.reflexiveDelay = 0
			return simulatePunch(hard, easy, planHard, planEasy)
		}
		return simulatePunch(easy, hard, planEasy, planHard)
	}
	if got := run(false); got != "ipv4" {
		t.Fatalf("easy side first: path %q, want ipv4", got)
	}
	if got := run(true); got != "" {
		t.Fatalf("hard side first: path %q, want none (the router poisons the flow)", got)
	}
}

func TestPredictedPortPacingCutsFailedAttemptIO(t *testing.T) {
	run := func(repeatPredictions bool) int {
		a := carrierNAT("112.96.1.1", true, randomPorts(41, 1024, 65535))
		b := carrierNAT("117.136.2.2", true, randomPorts(42, 1024, 65535))
		a.connect(0)
		b.connect(0)
		planA := planPunch(b.sessionAbout(), a.selfNAT(), 0)
		planB := planPunch(a.sessionAbout(), b.selfNAT(), 0)
		if repeatPredictions {
			planA.primaryCount, planB.primaryCount = 0, 0 // previous every-round behaviour
		}
		if path := simulatePunch(a, b, planA, planB); path != "" {
			t.Fatalf("random endpoint-dependent NATs unexpectedly found %s", path)
		}
		return a.sent + b.sent
	}
	previous, paced := run(true), run(false)
	// One punch timeout is 20 rounds (punchSchedule: 11 in the first 2 s,
	// then one a second until 12 s). Repeating the 12 predicted ports in
	// every round after the first-round limit sends them in 15 rounds;
	// pacing sends them in 6 (every p2pPredictionInterval), so a failed
	// attempt costs less than half. The older 18 s schedule had ~70 rounds,
	// where the saving was over two thirds.
	if paced*2 >= previous {
		t.Fatalf("predicted-port pacing sent %d packets; previous behaviour sent %d", paced, previous)
	}
	t.Logf("failed attempt: %d packets paced vs %d before (%.1f%% fewer)", paced, previous,
		100*float64(previous-paced)/float64(previous))
}

func TestDoubleSequentialNATWithUnrelatedMappingsNeedsRelay(t *testing.T) {
	a := carrierNAT("112.96.1.1", true, sequentialPorts(30000, 1))
	b := carrierNAT("117.136.2.2", true, sequentialPorts(40000, 1))
	a.connect(40)
	b.connect(40)
	planA := planPunch(b.sessionAbout(), a.selfNAT(), 0)
	planB := planPunch(a.sessionAbout(), b.selfNAT(), 0)
	if path := simulatePunch(a, b, planA, planB); path != "" {
		t.Fatalf("endpoint-dependent NATs unexpectedly found %q; sent %d + %d packets", path, a.sent, b.sent)
	}
}

func TestPlanPunchRoles(t *testing.T) {
	cgnat := carrierNAT("112.96.1.1", true, sequentialPorts(30000, 1))
	home := homeRouter("198.51.100.7")
	server := publicHost("203.0.113.80")
	cgnat.connect(0)
	home.connect(0)
	server.connect(0)

	// The strict side aims only at the easy side's endpoints, observed
	// first, and predicts nothing (each extra destination would cost it a
	// fresh carrier port). It speaks second: its first send to the easy
	// side's public endpoint waits until the easy side has sent.
	strict := planPunch(home.sessionAbout(), cgnat.selfNAT(), 0)
	if strict.self != natClassRewriting || strict.peer != natClassPreserving || len(strict.spray) != 0 {
		t.Fatalf("strict plan: %s/%s spray=%d", strict.self, strict.peer, len(strict.spray))
	}
	if len(strict.targets) != 2 || strict.targets[0].String() != home.observed.String() {
		t.Fatalf("strict targets = %v", strict.targets)
	}
	if strict.reflexiveDelay != p2pHardSideDelay {
		t.Fatalf("strict side sends at %s, want %s", strict.reflexiveDelay, p2pHardSideDelay)
	}
	// Towards a public (or port-mapped) peer the strict side does not wait:
	// that endpoint accepts anyone.
	if toServer := planPunch(server.sessionAbout(), cgnat.selfNAT(), 0); toServer.peer != natClassPublic || toServer.reflexiveDelay != 0 {
		t.Fatalf("strict towards public peer: %s delay=%s", toServer.peer, toServer.reflexiveDelay)
	}

	// The easy side starts at once and sprays the strict side's port
	// neighbourhood, at most p2pSprayPreservingPorts from a port-preserving
	// NAT and up to p2pSprayPorts from a public address.
	easy := planPunch(cgnat.sessionAbout(), home.selfNAT(), 0)
	if easy.reflexiveDelay != 0 || len(easy.spray) != p2pSprayPreservingPorts || easy.sweeps != p2pSpraySweeps {
		t.Fatalf("easy plan delay=%s spray=%d sweeps=%d", easy.reflexiveDelay, len(easy.spray), easy.sweeps)
	}
	if retry := planPunch(cgnat.sessionAbout(), home.selfNAT(), 1); len(retry.spray) != p2pSprayPreservingPorts {
		t.Fatalf("retry spray = %d", len(retry.spray))
	}
	public := planPunch(cgnat.sessionAbout(), server.selfNAT(), 0)
	if public.self != natClassPublic || len(public.spray) != p2pSprayFirstPorts {
		t.Fatalf("public plan: %s spray=%d", public.self, len(public.spray))
	}
	if retry := planPunch(cgnat.sessionAbout(), server.selfNAT(), 1); len(retry.spray) != p2pSprayPorts {
		t.Fatalf("public retry spray = %d", len(retry.spray))
	}
	// Spraying stops after p2pSprayMaxAttempts failures.
	if late := planPunch(cgnat.sessionAbout(), server.selfNAT(), p2pSprayMaxAttempts); len(late.spray) != 0 || p2pSprayMaxAttempts != 2 {
		t.Fatalf("spray after %d attempts", p2pSprayMaxAttempts)
	}
	// Unknown own NAT (no RegisterAck yet): no spray.
	if unknown := planPunch(cgnat.sessionAbout(), natClassUnknown, 0); len(unknown.spray) != 0 {
		t.Fatal("spray without knowing this side's NAT")
	}
	// A mapped side never sprays.
	if mapped := planPunch(cgnat.sessionAbout(), natClassMapped, 0); len(mapped.spray) != 0 {
		t.Fatal("port-mapped side sprays")
	}
	// Easy↔easy and hard↔hard: both start at once.
	other := homeRouter("203.0.113.50")
	other.lan = "192.168.0.5"
	other.connect(0)
	if p := planPunch(other.sessionAbout(), home.selfNAT(), 0); p.reflexiveDelay != 0 {
		t.Fatalf("easy↔easy delayed by %s", p.reflexiveDelay)
	}
	cgnat2 := carrierNAT("117.136.2.2", true, sequentialPorts(40000, 1))
	cgnat2.connect(0)
	if p := planPunch(cgnat2.sessionAbout(), cgnat.selfNAT(), 0); p.reflexiveDelay != 0 {
		t.Fatalf("hard↔hard delayed by %s", p.reflexiveDelay)
	}
}
