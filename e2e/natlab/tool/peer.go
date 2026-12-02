package main

// peer is the pluggable lab client: Rung 3 classification against the two
// observers, a deterministic plan both sides compute from the same pair of
// reports, and the punch strategies of design §2 (Rungs 4-7) plus the D5
// hard<->hard "double-block" rung. It is a strategy test bench, not
// wantasticd: punches are 18-byte HMAC'd packets, not WireGuard.

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"math"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type peerCfg struct {
	coord, session, role, strategy string
	pps, burst                     float64
	deadline, dbDeadline           time.Duration
	portLo, portHi                 int
	primeTTLFallback               int
	forceTTL                       int
	primeFullTTL                   bool
	calibSamePort                  bool
	design3e                       bool
	rung4Prime                     bool
	k, n                           int
	dbBudget, dbMaxR               int
	nat64                          string
	verbose                        bool
}

// Info is what each side publishes to the other through the coordinator
// (the lab stand-in for NatReport + PunchRelay).
type Info struct {
	Role      string   `json:"role"`
	Class     string   `json:"class"`
	Filter    string   `json:"filter"`
	Observed  string   `json:"observed"`
	ObservedB string   `json:"observed_b"`
	Local     string   `json:"local"`
	Stride    int      `json:"stride,omitempty"`
	Lambda    float64  `json:"lambda,omitempty"`
	WinLo     int      `json:"win_lo,omitempty"`
	WinHi     int      `json:"win_hi,omitempty"`
	Samples   []int    `json:"samples,omitempty"`
	TTLPrime  int      `json:"ttl_prime"`
	TTLSource string   `json:"ttl_source,omitempty"`
	V6        []string `json:"v6,omitempty"`
}

func (i Info) pubIP() string {
	h, _, _ := net.SplitHostPort(i.Observed)
	return h
}

func (i Info) window() int {
	if i.WinHi <= 0 {
		return 0
	}
	return i.WinHi - i.WinLo + 1
}

func classRank(c string) int {
	switch c {
	case "public":
		return 0
	case "mapped":
		return 1
	case "eim":
		return 2
	case "eim-unverified":
		return 3
	case "edm-seq":
		return 4
	case "edm-block":
		return 5
	case "edm-wide":
		return 6
	case "udp-blocked":
		return 8
	}
	return 7
}

type rxEvent struct{ payload string }

type peerState struct {
	cfg   peerCfg
	ctl   *ctlConn
	key   []byte
	me    byte
	b     *bucket
	stop  chan struct{}
	once  sync.Once
	done  chan struct{}
	peerC chan Info
	goC   chan int64
	evC   chan Msg
	relC  chan struct{}

	mu      sync.Mutex
	socks   []*sock
	pending map[string]chan rxEvent
	dsts    map[string]struct{}
	winSrc  string
	lastAck map[string]time.Time

	firstRx                             atomic.Int64
	nRung4, nPrime, nPool, nSweep, nAck atomic.Int64
	nProbe                              atomic.Int64
	nPoolSocks                          atomic.Int64
	winSock                             atomic.Int64
	self, other                         Info
}

func runPeer(args []string) {
	fs := flag.NewFlagSet("peer", flag.ExitOnError)
	var c peerCfg
	fs.StringVar(&c.coord, "coord", envOr("NATLAB_COORD", fmt.Sprintf("%s:%d", obsA, ctlPort)), "coordinator control address")
	fs.StringVar(&c.session, "session", os.Getenv("NATLAB_SESSION"), "session id (same on both sides)")
	fs.StringVar(&c.role, "role", os.Getenv("NATLAB_ROLE"), "a or b")
	fs.StringVar(&c.strategy, "strategy", envOr("NATLAB_STRATEGY", "auto"),
		"auto | rung4 | rung4-ordered | predict | birthday | doubleblock | none")
	fs.Float64Var(&c.pps, "pps", envFloat("NATLAB_PPS", 100), "per-agent token bucket rate (design §2.0: 100)")
	fs.Float64Var(&c.burst, "burst", 20, "token bucket burst")
	fs.DurationVar(&c.deadline, "deadline", envDur("NATLAB_DEADLINE", 12*time.Second), "direct attempt deadline (design: 12 s)")
	fs.DurationVar(&c.dbDeadline, "db-deadline", envDur("NATLAB_DB_DEADLINE", 30*time.Second), "deadline when the plan is doubleblock")
	fs.IntVar(&c.portLo, "port-lo", envInt("NATLAB_PORT_LO", 0), "main socket port range low")
	fs.IntVar(&c.portHi, "port-hi", envInt("NATLAB_PORT_HI", 0), "main socket port range high")
	fs.IntVar(&c.primeTTLFallback, "prime-ttl-fallback", envInt("NATLAB_PRIME_TTL", 0),
		"TTL to prime with when calibration is impossible (EDM side); the runner passes layers+1")
	fs.IntVar(&c.forceTTL, "prime-ttl", envInt("NATLAB_FORCE_TTL", 0), "force this prime TTL (skip calibration)")
	fs.BoolVar(&c.primeFullTTL, "prime-full-ttl", envBool("NATLAB_PRIME_FULL_TTL"), "prime at TTL 64 (the poisoning arm)")
	fs.BoolVar(&c.calibSamePort, "calib-same-port", envBool("NATLAB_CALIB_SAME_PORT"), "calibrate every TTL step against the same observer port (design 3d as written)")
	fs.BoolVar(&c.design3e, "design-3e", envBool("NATLAB_DESIGN_3E"),
		"3e exactly as the design: EIF probe from observer B:P1, then 3a to B:P1 (poisons on some routers)")
	fs.BoolVar(&c.rung4Prime, "rung4-prime", envBool("NATLAB_RUNG4_PRIME"),
		"Rung 4 opens with one low-TTL punch per target (when ttl_prime is known), full TTL from +100 ms")
	fs.IntVar(&c.k, "k", envInt("NATLAB_K", 0), "override prime count K")
	fs.IntVar(&c.n, "n", envInt("NATLAB_N", 0), "override hard-side pool size N")
	fs.IntVar(&c.dbBudget, "db-budget", envInt("NATLAB_DB_BUDGET", 1024), "doubleblock packet budget per side")
	fs.IntVar(&c.dbMaxR, "db-max-r", envInt("NATLAB_DB_MAX_R", 1024), "auto plan: largest learned window for doubleblock")
	fs.StringVar(&c.nat64, "nat64", os.Getenv("NATLAB_NAT64"), "NAT64 /96 prefix (IPv6-only client), e.g. 64:ff9b::")
	fs.BoolVar(&c.verbose, "v", envBool("NATLAB_VERBOSE"), "log to stderr")
	fs.Parse(args)
	if c.session == "" || (c.role != "a" && c.role != "b") {
		log.Fatal("peer: -session and -role a|b are required")
	}
	p := &peerState{cfg: c, key: sessionKey(c.session), me: c.role[0], b: newBucket(c.pps, c.burst),
		stop: make(chan struct{}), done: make(chan struct{}), peerC: make(chan Info, 1),
		goC: make(chan int64, 1), evC: make(chan Msg, 16), relC: make(chan struct{}, 1),
		pending: map[string]chan rxEvent{}, dsts: map[string]struct{}{}, lastAck: map[string]time.Time{}}
	p.winSock.Store(-1)
	if err := p.main(); err != nil {
		log.Fatalf("peer %s: %v", c.role, err)
	}
}

func (p *peerState) logf(f string, a ...any) {
	if p.cfg.verbose {
		log.Printf("[%s] "+f, append([]any{p.cfg.role}, a...)...)
	}
}

func (p *peerState) main() error {
	var conn net.Conn
	var err error
	for i := 0; i < 100; i++ {
		if conn, err = net.DialTimeout("tcp", p.cfg.coord, time.Second); err == nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if err != nil {
		return fmt.Errorf("coord: %w", err)
	}
	p.ctl = newCtl(conn)
	if err := p.ctl.send(Msg{T: "hello", Session: p.cfg.session, Role: p.cfg.role}); err != nil {
		return err
	}
	go p.ctlLoop()

	fam := "udp4"
	if p.cfg.nat64 != "" {
		fam = "udp6"
	}
	mc, port, err := listenInRangeFam(fam, p.cfg.portLo, p.cfg.portHi)
	if err != nil {
		return err
	}
	p.addSock(mc, port)
	if fam == "udp4" {
		if c6, err := net.ListenUDP("udp6", &net.UDPAddr{Port: port}); err == nil {
			p.addSock(c6, port) // index 1: IPv6 twin of the main socket
		}
	}

	p.classify()
	_ = p.ctl.send(Msg{T: "info", Data: mustJSON(p.self)})
	select {
	case p.other = <-p.peerC:
	case <-time.After(90 * time.Second):
		return fmt.Errorf("no peer info")
	}
	plan := decide(p.self, p.other, p.cfg)
	p.logf("self=%+v other=%+v plan=%+v", p.self, p.other, plan)
	_ = p.ctl.send(Msg{T: "ready"})
	var t0 int64
	select {
	case t0 = <-p.goC:
	case <-time.After(60 * time.Second):
		return fmt.Errorf("no go")
	}
	dl := p.cfg.deadline
	if plan.Strategy == "doubleblock" {
		dl = p.cfg.dbDeadline
	}
	start := time.Unix(0, t0)
	p.execute(plan, start)
	select {
	case <-p.done:
	case <-time.After(time.Until(start.Add(dl))):
	}
	p.once.Do(func() { close(p.stop) })
	relayOK := false
	if p.firstRx.Load() == 0 || !p.isDone() {
		// Relay floor: the coordinator path always carries traffic.
		_ = p.ctl.send(Msg{T: "relay", Data: mustJSON("ping")})
		select {
		case <-p.relC:
			relayOK = true
		case <-time.After(1500 * time.Millisecond):
		}
	} else {
		relayOK = true
	}
	// Give an in-flight ack a moment so the coordinator sees both first_rx.
	if p.firstRx.Load() != 0 && !p.isDone() {
		select {
		case <-p.done:
		case <-time.After(500 * time.Millisecond):
		}
	}
	p.mu.Lock()
	nd, winSrc := len(p.dsts), p.winSrc
	p.mu.Unlock()
	res := map[string]any{
		"role": p.cfg.role, "strategy_req": p.cfg.strategy, "strategy": plan.Strategy, "reason": plan.Reason,
		"easy": plan.Easy, "p_est": round3(plan.PEst), "k": plan.K, "n": plan.N, "m": plan.M,
		"class": p.self.Class, "filter": p.self.Filter, "observed": p.self.Observed,
		"win_lo": p.self.WinLo, "win_hi": p.self.WinHi, "stride": p.self.Stride, "lambda": round3(p.self.Lambda),
		"ttl_prime": p.self.TTLPrime, "ttl_source": p.self.TTLSource,
		"first_rx": p.firstRx.Load(), "relay_ok": relayOK, "win_sock": p.winSock.Load(), "win_src": winSrc,
		"pkts": map[string]int64{"rung4": p.nRung4.Load(), "prime": p.nPrime.Load(), "pool": p.nPool.Load(),
			"sweep": p.nSweep.Load(), "ack": p.nAck.Load(), "probe": p.nProbe.Load()},
		"punch_pkts":    p.nRung4.Load() + p.nPrime.Load() + p.nPool.Load() + p.nSweep.Load() + p.nAck.Load(),
		"distinct_dsts": nd, "pool_socks": p.nPoolSocks.Load(),
	}
	_ = p.ctl.send(Msg{T: "result", Data: mustJSON(res)})
	time.Sleep(200 * time.Millisecond)
	return nil
}

func (p *peerState) isDone() bool {
	select {
	case <-p.done:
		return true
	default:
		return false
	}
}

func (p *peerState) ctlLoop() {
	for {
		m, err := p.ctl.recv()
		if err != nil {
			return
		}
		switch m.T {
		case "info":
			var i Info
			if json.Unmarshal(m.Data, &i) == nil {
				p.peerC <- i
			}
		case "go":
			p.goC <- m.T0
		case "event":
			select {
			case p.evC <- m:
			default:
			}
		case "relay":
			select {
			case p.relC <- struct{}{}:
			default:
			}
		case "done":
			select {
			case <-p.done:
			default:
				close(p.done)
			}
		}
	}
}

func listenInRangeFam(fam string, lo, hi int) (*net.UDPConn, int, error) {
	if fam == "udp4" {
		return listenInRange4(lo, hi)
	}
	for i := 0; i < 64; i++ {
		port := 0
		if lo > 0 && hi >= lo {
			port = lo + int(randUint32()%uint32(hi-lo+1))
		}
		c, err := net.ListenUDP(fam, &net.UDPAddr{Port: port})
		if err == nil {
			return c, c.LocalAddr().(*net.UDPAddr).Port, nil
		}
	}
	return nil, 0, fmt.Errorf("bind failed")
}

func listenInRange4(lo, hi int) (*net.UDPConn, int, error) {
	for i := 0; i < 64; i++ {
		port := 0
		if lo > 0 && hi >= lo {
			port = lo + int(randUint32()%uint32(hi-lo+1))
		}
		c, err := net.ListenUDP("udp4", &net.UDPAddr{Port: port})
		if err == nil {
			return c, c.LocalAddr().(*net.UDPAddr).Port, nil
		}
	}
	return nil, 0, fmt.Errorf("bind failed")
}

func (p *peerState) addSock(c *net.UDPConn, port int) *sock {
	p.mu.Lock()
	s := &sock{idx: len(p.socks), c: c, port: port, ttl: 64}
	p.socks = append(p.socks, s)
	p.mu.Unlock()
	go p.rx(s)
	return s
}

func (p *peerState) newSock() *sock {
	fam := "udp4"
	if p.cfg.nat64 != "" {
		fam = "udp6"
	}
	c, err := net.ListenUDP(fam, &net.UDPAddr{})
	if err != nil {
		return nil
	}
	return p.addSock(c, c.LocalAddr().(*net.UDPAddr).Port)
}

func (p *peerState) rx(s *sock) {
	buf := make([]byte, 2048)
	for {
		n, src, err := s.c.ReadFromUDP(buf)
		if err != nil {
			return
		}
		b := buf[:n]
		switch {
		case n >= 16 && (string(b[:4]) == string(magicResp) || string(b[:4]) == string(magicProbe)):
			tx := string(b[4:16])
			p.mu.Lock()
			ch := p.pending[tx]
			p.mu.Unlock()
			if ch != nil {
				select {
				case ch <- rxEvent{payload: string(b[16:])}:
				default:
				}
			}
		case n == 18:
			kind, role, ok := parsePunch(p.key, b)
			if !ok || role == p.me {
				continue
			}
			p.onPunch(s, src, kind)
		}
	}
}

func (p *peerState) onPunch(s *sock, src *net.UDPAddr, kind byte) {
	now := time.Now().UnixNano()
	if p.firstRx.CompareAndSwap(0, now) {
		p.winSock.Store(int64(s.idx))
		p.mu.Lock()
		p.winSrc = src.String()
		p.mu.Unlock()
		p.logf("first authenticated %c from %s on socket %d (local port %d)", kind, src, s.idx, s.port)
		_ = p.ctl.send(Msg{T: "direct"})
	}
	if kind != 'P' {
		return
	}
	key := fmt.Sprintf("%d/%s", s.idx, src)
	p.mu.Lock()
	last := p.lastAck[key]
	okToAck := time.Since(last) >= 100*time.Millisecond // <= 10 replies/s per source
	if okToAck {
		p.lastAck[key] = time.Now()
	}
	p.mu.Unlock()
	if okToAck {
		p.nAck.Add(1)
		_ = s.sendTTL(64, src, punchPacket(p.key, 'A', p.me, 0))
	}
}

// expect registers a pending transaction; the returned func unregisters it.
func (p *peerState) expect(tx []byte) (chan rxEvent, func()) {
	ch := make(chan rxEvent, 1)
	p.mu.Lock()
	p.pending[string(tx)] = ch
	p.mu.Unlock()
	return ch, func() { p.mu.Lock(); delete(p.pending, string(tx)); p.mu.Unlock() }
}

// dst maps an IPv4 "ip:port" into the NAT64 prefix when the client is
// IPv6-only; otherwise it is a plain resolve.
func (p *peerState) dst(hostport string) *net.UDPAddr {
	a := udpAddr(hostport)
	if a == nil || p.cfg.nat64 == "" || a.IP.To4() == nil {
		return a
	}
	pre := net.ParseIP(p.cfg.nat64)
	if pre == nil {
		return a
	}
	ip := make(net.IP, 16)
	copy(ip, pre.To16())
	copy(ip[12:], a.IP.To4())
	return &net.UDPAddr{IP: ip, Port: a.Port}
}

func (p *peerState) stun(s *sock, server string, ttl int) (string, bool) {
	tx := newTxid()
	ch, cancel := p.expect(tx)
	defer cancel()
	pkt := append(append([]byte{}, magicReq...), tx...)
	for try := 0; try < 2; try++ {
		_ = s.sendTTL(ttl, p.dst(server), pkt)
		p.nProbe.Add(1)
		select {
		case ev := <-ch:
			return ev.payload, true
		case <-time.After(300 * time.Millisecond):
		}
	}
	return "", false
}

func (p *peerState) askProbe(from, to string) bool {
	tx := newTxid()
	ch, cancel := p.expect(tx)
	defer cancel()
	_ = p.ctl.send(Msg{T: "probe", From: from, To: to, Txid: tx})
	select {
	case <-ch:
		return true
	case <-time.After(300 * time.Millisecond):
		return false
	}
}

func localIPTo(dst string) string {
	c, err := net.Dial("udp", dst)
	if err != nil {
		return ""
	}
	defer c.Close()
	return c.LocalAddr().(*net.UDPAddr).IP.String()
}

// classify implements Rung 3a/3b/3d/3e against the lab observers.
func (p *peerState) classify() {
	main := p.socks[0]
	i := &p.self
	i.Role = p.cfg.role
	i.Filter = "unknown"
	obsAAddr := fmt.Sprintf("%s:%d", obsA, obsPort)
	obsBAddr := fmt.Sprintf("%s:%d", obsB, obsPort)
	lip := localIPTo(p.dst(obsAAddr).String())
	i.Local = net.JoinHostPort(lip, strconv.Itoa(main.port))
	i.V6 = globalV6(main.port)
	oa, ok := p.stun(main, obsAAddr, 64)
	if !ok {
		i.Class = "udp-blocked"
		return
	}
	i.Observed = oa
	// 3e: unsolicited probe from observer B before anything was sent to B.
	// Robust order (default): the probes come from B ports that 3a never
	// uses. Design order: from B:P1, which 3a then queries; on a router that
	// confirms unsolicited inbound (poison) that remaps the 3a mapping.
	probe1, probe2 := fmt.Sprintf("%s:%d", obsB, obsPort2), fmt.Sprintf("%s:%d", obsB, obsPort3)
	if p.cfg.design3e {
		probe1, probe2 = obsBAddr, fmt.Sprintf("%s:%d", obsB, obsPort2)
	}
	if p.askProbe(probe1, oa) {
		i.Filter = "eif"
	}
	ob, okb := p.stun(main, obsBAddr, 64)
	i.ObservedB = ob
	if i.Filter != "eif" && okb {
		if p.askProbe(probe2, ob) {
			i.Filter = "adf"
		} else {
			i.Filter = "apdf"
		}
	}
	_, oaPort, _ := net.SplitHostPort(oa)
	switch {
	case p.cfg.nat64 == "" && oa == i.Local:
		i.Class = "public"
	case !okb && oaPort == strconv.Itoa(main.port):
		i.Class = "eim-unverified"
	case !okb:
		i.Class = "unknown"
	case oa == ob:
		i.Class = "eim"
	default:
		p.sample()
	}
	// 3d: TTL calibration, only on a side that may prime (EIM + APDF).
	switch {
	case p.cfg.forceTTL > 0:
		i.TTLPrime, i.TTLSource = p.cfg.forceTTL, "forced"
	case classRank(i.Class) <= 3 && i.Class != "public" && i.Filter == "apdf":
		for t := 1; t <= 8; t++ {
			port := calibBase + t - 1
			if p.cfg.calibSamePort {
				port = calibBase
			}
			c := fmt.Sprintf("%s:%d", obsB, port)
			_ = main.sendTTL(t, p.dst(c), append(append([]byte{}, magicPrime...), newTxid()...))
			p.nProbe.Add(1)
			if p.askProbe(c, oa) {
				i.TTLPrime, i.TTLSource = t, "calibrated"
				break
			}
		}
		if i.TTLPrime == 0 && p.cfg.primeTTLFallback > 0 {
			i.TTLPrime, i.TTLSource = p.cfg.primeTTLFallback, "topology(calibration failed)"
		}
	case p.cfg.primeTTLFallback > 0:
		i.TTLPrime, i.TTLSource = p.cfg.primeTTLFallback, "topology"
	}
}

type allocSample struct {
	t           time.Time
	ip          string
	port, lport int
}

// sample is Rung 3b: S=6 fresh sockets, 10 ms apart, to observer A.
func (p *peerState) sample() {
	var ss []allocSample
	take := func(n int) {
		for j := 0; j < n; j++ {
			s := p.newSock()
			if s == nil {
				continue
			}
			if o, ok := p.stun(s, fmt.Sprintf("%s:%d", obsA, obsPort), 64); ok {
				h, pt, _ := net.SplitHostPort(o)
				port, _ := strconv.Atoi(pt)
				ss = append(ss, allocSample{time.Now(), h, port, s.port})
			}
			s.c.Close()
			time.Sleep(10 * time.Millisecond)
		}
	}
	take(6)
	i := &p.self
	if len(ss) < 4 {
		i.Class = "unknown"
		return
	}
	ports := make([]int, len(ss))
	ipVaries := false
	for j, s := range ss {
		ports[j] = s.port
		if s.ip != ss[0].ip {
			ipVaries = true
		}
	}
	i.Samples = ports
	// Stride: >=4 of 5 deltas equal some s, 0<|s|<=32.
	counts := map[int]int{}
	for j := 1; j < len(ports); j++ {
		counts[ports[j]-ports[j-1]]++
	}
	best, bestN := 0, 0
	for d, c := range counts {
		if c > bestN && d != 0 && d >= -32 && d <= 32 {
			best, bestN = d, c
		}
	}
	lo, hi := ports[0], ports[0]
	for _, q := range ports {
		lo, hi = min(lo, q), max(hi, q)
	}
	span := hi - lo
	g := int(math.Ceil(float64(span) / float64(len(ports)-1)))
	i.WinLo, i.WinHi = max(1, lo-g), min(65535, hi+g)
	switch {
	case ipVaries:
		i.Class = "edm-wide"
	case bestN >= len(ports)-2 && bestN >= 4:
		i.Class, i.Stride = "edm-seq", best
		sum := 0.0
		for j := 1; j < len(ports); j++ {
			d := ports[j] - ports[j-1]
			if d%best == 0 && d/best >= 1 {
				sum += float64(d/best - 1)
			}
		}
		dt := ss[len(ss)-1].t.Sub(ss[0].t).Seconds()
		if sum == 0 {
			// Quiet sample: one more 2-socket sample about 1 s later.
			last := ss[len(ss)-1]
			time.Sleep(time.Second)
			before := len(ss)
			take(2)
			if len(ss) > before {
				n := ss[len(ss)-1]
				d := n.port - last.port
				if d%best == 0 {
					sum = float64(d/best - 2)
				}
				dt = n.t.Sub(last.t).Seconds()
			}
		}
		if dt > 0 {
			i.Lambda = math.Max(0, math.Min(50, sum/dt))
		}
	case span <= 8192:
		i.Class = "edm-block"
	default:
		i.Class = "edm-wide"
	}
}

func globalV6(port int) []string {
	var out []string
	addrs, _ := net.InterfaceAddrs()
	for _, a := range addrs {
		n, ok := a.(*net.IPNet)
		if !ok || n.IP.To4() != nil || !n.IP.IsGlobalUnicast() {
			continue
		}
		out = append(out, net.JoinHostPort(n.IP.String(), strconv.Itoa(port)))
	}
	return out
}

// Plan is computed identically on both sides from (a, b) reports.
type Plan struct {
	Strategy string  `json:"strategy"`
	Easy     string  `json:"easy"` // role of the easy side (or the primer for doubleblock)
	Reason   string  `json:"reason"`
	PEst     float64 `json:"p_est"`
	K, N, M  int
}

func decide(self, other Info, c peerCfg) Plan {
	a, b := self, other
	if self.Role == "b" {
		a, b = other, self
	}
	if c.strategy == "none" {
		return Plan{Strategy: "none", Reason: "forced relay-only control"}
	}
	if a.Class == "udp-blocked" || b.Class == "udp-blocked" {
		// Rung 8 (TCP simultaneous open) is not implemented in the lab tool.
		return Plan{Strategy: "none", Reason: "udp blocked on one side: relay (Rung 8 not in tool)"}
	}
	ra, rb := classRank(a.Class), classRank(b.Class)
	easy, hard := a, b
	if rb < ra {
		easy, hard = b, a
	}
	pl := Plan{Easy: easy.Role}
	birthday := func() {
		r := hard.window()
		span := r
		if len(hard.Samples) > 1 {
			lo, hi := hard.Samples[0], hard.Samples[0]
			for _, q := range hard.Samples {
				lo, hi = min(lo, q), max(hi, q)
			}
			span = hi - lo
		}
		n := min(32, span/16)
		if span >= 2048 {
			n = min(64, span/16)
		}
		n = max(n, 1)
		if c.n > 0 {
			n = c.n
		}
		k := min(256, int(math.Ceil(float64(r)*math.Log(10)/float64(n))))
		k = min(k, max(r, 1))
		if c.k > 0 {
			k = c.k
		}
		pl.K, pl.N = k, n
		if r > 0 {
			pl.PEst = 1 - math.Exp(-float64(n*k)/float64(r))
		}
	}
	double := func() {
		// Primer = a primes K ports of b's window at low TTL; sweeper = b sends
		// M packets across a's window from fresh sockets (one pass per socket).
		ra, rb := a.window(), b.window()
		k := min(c.dbBudget, max(rb, 1))
		m := c.dbBudget
		if c.k > 0 {
			k = c.k
		}
		if c.n > 0 {
			m = c.n * max(ra, 1)
		}
		pl.Easy, pl.K, pl.M = "a", k, m
		if ra > 0 && rb > 0 {
			pl.PEst = 1 - math.Exp(-float64(k)*float64(m)/(float64(ra)*float64(rb)))
		}
	}
	if c.strategy != "auto" && c.strategy != "" {
		pl.Strategy, pl.Reason = c.strategy, "forced"
		switch c.strategy {
		case "birthday":
			birthday()
		case "doubleblock":
			double()
		}
		return pl
	}
	switch {
	case ra <= 3 && rb <= 3:
		pl.Strategy, pl.Reason = "rung4", "easy<->easy"
	case ra <= 3 || rb <= 3:
		switch {
		case easy.Class == "public" || easy.Filter == "eif" || easy.Filter == "adf":
			pl.Strategy, pl.Reason = "rung4", "easy side "+easy.Filter+": hard side's t=0 send lands"
		case hard.Class == "edm-seq":
			pl.Strategy, pl.Reason = "predict", "easy apdf <-> edm-seq"
		case hard.Class == "edm-block":
			birthday()
			if pl.PEst >= 0.5 {
				pl.Strategy, pl.Reason = "birthday", "easy apdf <-> edm-block"
			} else {
				pl.Strategy, pl.Reason = "relay", "birthday P_est < 0.5"
			}
		default:
			pl.Strategy, pl.Reason = "relay", "easy apdf <-> "+hard.Class
		}
	default:
		if a.Class == "edm-block" && b.Class == "edm-block" && a.window() <= c.dbMaxR && b.window() <= c.dbMaxR {
			double()
			if pl.PEst >= 0.5 {
				pl.Strategy, pl.Reason = "doubleblock", "hard<->hard, both blocks small"
				return pl
			}
		}
		pl.Strategy, pl.Reason = "relay", "hard<->hard ("+a.Class+"/"+b.Class+")"
		pl.PEst = 0
	}
	return pl
}

// ---- execution ----

func (p *peerState) execute(pl Plan, start time.Time) {
	iAmEasy := pl.Easy == p.cfg.role
	switch pl.Strategy {
	case "none", "":
		return
	case "relay", "rung4":
		go p.rung4(start, 0)
	case "rung4-ordered":
		d := time.Duration(0)
		if !iAmEasy {
			d = 400 * time.Millisecond
		}
		go p.rung4(start, d)
	case "predict":
		if iAmEasy {
			go p.rung4(start, 0)
			go func() {
				w := p.waitEvent("window", 3*time.Second)
				if w != nil {
					p.prime(p.other.pubIP(), w.Ports)
				}
				_ = p.ctl.send(Msg{T: "event", Data: mustJSON(event{Kind: "primeDone"})})
			}()
		} else {
			go func() {
				w := p.predictWindow()
				_ = p.ctl.send(Msg{T: "event", Data: mustJSON(event{Kind: "window", Ports: w})})
				p.waitEvent("primeDone", 3*time.Second+time.Duration(float64(len(w))/p.cfg.pps*float64(time.Second)))
				p.rung4(time.Now(), 0)
			}()
		}
	case "birthday":
		if iAmEasy {
			go p.rung4(start, 0)
			go func() {
				p.prime(p.other.pubIP(), pick(p.other.WinLo, p.other.WinHi, pl.K))
				_ = p.ctl.send(Msg{T: "event", Data: mustJSON(event{Kind: "primeDone"})})
			}()
		} else {
			go func() {
				p.waitEvent("primeDone", 4*time.Second+time.Duration(float64(pl.K)/p.cfg.pps*float64(time.Second)))
				go p.pool(pl.N)
				p.rung4(time.Now(), 0)
			}()
		}
	case "doubleblock":
		if p.cfg.role == "a" {
			go func() {
				p.prime(p.other.pubIP(), pick(p.other.WinLo, p.other.WinHi, pl.K))
				_ = p.ctl.send(Msg{T: "event", Data: mustJSON(event{Kind: "primeDone"})})
			}()
		} else {
			go func() {
				p.waitEvent("primeDone", 5*time.Second+time.Duration(float64(pl.K)/p.cfg.pps*float64(time.Second)))
				p.sweep(p.other.pubIP(), p.other.WinLo, p.other.WinHi, pl.M)
			}()
		}
	}
}

type event struct {
	Kind  string `json:"kind"`
	Ports []int  `json:"ports,omitempty"`
}

func (p *peerState) waitEvent(kind string, d time.Duration) *event {
	t := time.After(d)
	for {
		select {
		case m := <-p.evC:
			var e event
			if json.Unmarshal(m.Data, &e) == nil && e.Kind == kind {
				return &e
			}
		case <-t:
			p.logf("timeout waiting for %s", kind)
			return nil
		case <-p.stop:
			return nil
		}
	}
}

func (p *peerState) stopped() bool {
	if p.firstRx.Load() != 0 {
		return true
	}
	select {
	case <-p.stop:
		return true
	default:
		return false
	}
}

func (p *peerState) send(s *sock, ttl int, dst *net.UDPAddr, ctr *atomic.Int64) bool {
	if dst == nil || !p.b.take(p.stop) || p.firstRx.Load() != 0 {
		return false
	}
	// Count before sending: on veth the whole delivery, the peer's ack and
	// our own receive can complete inside this sendto.
	seq := ctr.Add(1)
	p.mu.Lock()
	p.dsts[dst.String()] = struct{}{}
	p.mu.Unlock()
	if s.sendTTL(ttl, dst, punchPacket(p.key, 'P', p.me, uint32(seq))) != nil {
		ctr.Add(-1)
	}
	return true
}

// rung4: authenticated punches to the peer's candidates on the design's
// schedule (0,50,100,150,200,300,450,700,1000,1500,2000 ms, then 1/s).
func (p *peerState) rung4(start time.Time, delay time.Duration) {
	offs := []int{0, 50, 100, 150, 200, 300, 450, 700, 1000, 1500, 2000}
	for t := 3000; t <= 60000; t += 1000 {
		offs = append(offs, t)
	}
	type tgt struct {
		s *sock
		a *net.UDPAddr
	}
	var tg []tgt
	if p.other.Observed != "" {
		tg = append(tg, tgt{p.socks[0], p.dst(p.other.Observed)})
	}
	if len(p.socks) > 1 && len(p.self.V6) > 0 {
		for _, v := range p.other.V6 {
			if a := udpAddr(v); a != nil {
				tg = append(tg, tgt{p.socks[1], a})
			}
		}
	}
	// LAN candidate only with the same egress IP: an unroutable private
	// destination would allocate a fresh EDM mapping for nothing.
	if p.other.Local != "" && p.other.pubIP() == p.self.pubIP() && p.self.pubIP() != "" {
		tg = append(tg, tgt{p.socks[0], p.dst(p.other.Local)})
	}
	if p.cfg.rung4Prime && p.self.TTLPrime > 0 {
		// Install our own filter state first, without reaching the peer's
		// NAT; a router that keeps state for unsolicited inbound then never
		// sees our packet before its own client has sent.
		select {
		case <-p.stop:
			return
		case <-time.After(time.Until(start.Add(delay))):
		}
		for _, t := range tg {
			if t.a.IP.To4() != nil || p.cfg.nat64 != "" {
				p.send(t.s, p.self.TTLPrime, t.a, &p.nPrime)
			}
		}
		delay += 100 * time.Millisecond
	}
	for _, o := range offs {
		at := start.Add(delay + time.Duration(o)*time.Millisecond)
		select {
		case <-p.stop:
			return
		case <-time.After(time.Until(at)):
		}
		for _, t := range tg {
			if p.stopped() {
				return
			}
			p.send(t.s, 64, t.a, &p.nRung4)
		}
	}
}

// prime is Rung 5: low-TTL packets from the main socket to (ip, port) for
// every port in ports, installing filter state on our own NAT(s) only.
func (p *peerState) prime(ip string, ports []int) {
	ttl := p.self.TTLPrime
	if p.cfg.primeFullTTL {
		ttl = 64
	}
	if ttl <= 0 {
		p.logf("no prime TTL; not priming")
		return
	}
	for _, port := range ports {
		if p.stopped() {
			return
		}
		p.send(p.socks[0], ttl, p.dst(net.JoinHostPort(ip, strconv.Itoa(port))), &p.nPrime)
	}
}

// pool is the Rung 7 hard side: N fresh sockets, each sends to the easy
// side's reflexive endpoint at +0, +500, +1000, +2000 ms.
func (p *peerState) pool(n int) {
	dst := p.dst(p.other.Observed)
	var socks []*sock
	for j := 0; j < n; j++ {
		if s := p.newSock(); s != nil {
			socks = append(socks, s)
		}
	}
	p.nPoolSocks.Store(int64(len(socks)))
	start := time.Now()
	for _, off := range []int{0, 500, 1000, 2000} {
		select {
		case <-p.stop:
			return
		case <-time.After(time.Until(start.Add(time.Duration(off) * time.Millisecond))):
		}
		for _, s := range socks {
			if p.stopped() {
				return
			}
			p.send(s, 64, dst, &p.nPool)
		}
	}
}

// sweep is the double-block sweeper: m packets over the primer's window,
// one shuffled pass per fresh socket, full TTL.
func (p *peerState) sweep(ip string, lo, hi, m int) {
	if hi < lo || hi == 0 {
		return
	}
	sent, passes := 0, 0
	for sent < m && !p.stopped() {
		s := p.newSock()
		if s == nil {
			return
		}
		passes++
		p.nPoolSocks.Store(int64(passes))
		for _, port := range pick(lo, hi, min(m-sent, hi-lo+1)) {
			if p.stopped() {
				return
			}
			if p.send(s, 64, p.dst(net.JoinHostPort(ip, strconv.Itoa(port))), &p.nSweep) {
				sent++
			}
		}
	}
}

// predictWindow is Rung 6a on the hard side: a 2-socket re-sample, then
// W = { e_last + s*j : j = 1 .. 1+ceil(lambda*dt)+3 }, capped at 64.
func (p *peerState) predictWindow() []int {
	last, s := 0, p.self.Stride
	if s == 0 {
		s = 1
	}
	for j := 0; j < 2; j++ {
		sk := p.newSock()
		if sk == nil {
			continue
		}
		if o, ok := p.stun(sk, fmt.Sprintf("%s:%d", obsA, obsPort), 64); ok {
			_, pt, _ := net.SplitHostPort(o)
			last, _ = strconv.Atoi(pt)
		}
		sk.c.Close()
	}
	dt := 0.64 + 0.2 + 0.05 // lab: hub RTTs ~0; 64-port prime at 100 pps; margin
	n := 1 + int(math.Ceil(p.self.Lambda*dt)) + 3
	n = min(n, 64)
	w := make([]int, 0, n)
	for j := 1; j <= n; j++ {
		q := last + s*j
		if q > 0 && q < 65536 {
			w = append(w, q)
		}
	}
	return w
}

// pick returns up to k distinct ports from [lo,hi], uniformly at random.
func pick(lo, hi, k int) []int {
	if hi < lo || k <= 0 {
		return nil
	}
	r := hi - lo + 1
	all := make([]int, r)
	for j := range all {
		all[j] = lo + j
	}
	for j := r - 1; j > 0; j-- {
		q := int(randUint32() % uint32(j+1))
		all[j], all[q] = all[q], all[j]
	}
	if k > r {
		k = r
	}
	return all[:k]
}

func round3(f float64) float64 { return math.Round(f*1000) / 1000 }

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}
func envInt(k string, d int) int {
	if v, err := strconv.Atoi(os.Getenv(k)); err == nil {
		return v
	}
	return d
}
func envFloat(k string, d float64) float64 {
	if v, err := strconv.ParseFloat(os.Getenv(k), 64); err == nil {
		return v
	}
	return d
}
func envDur(k string, d time.Duration) time.Duration {
	if v, err := time.ParseDuration(os.Getenv(k)); err == nil {
		return v
	}
	return d
}
func envBool(k string) bool {
	v := strings.ToLower(os.Getenv(k))
	return v == "1" || v == "true" || v == "yes"
}
