package device

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"os"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
)

// Real-socket NAT classification: the WireGuard bind, the receive hook, the
// NatReport probe requests and the allocation sample, as wantasticd runs
// them. TestWGNatEnvOnLoopback runs everywhere; TestNatlabClassify is the
// e2e/natlab driver (e2e/natlab/classify.sh) and skips outside the lab.

// stunHookBind is fallbackBind's STUN hook (internal/device/tcp_fallback.go)
// on a plain bind.
type stunHookBind struct {
	conn.Bind
	handler atomic.Pointer[func([]byte, conn.Endpoint) bool]
}

func (b *stunHookBind) SetP2PSTUNHandler(h func([]byte, conn.Endpoint) bool) {
	if h == nil {
		b.handler.Store(nil)
		return
	}
	b.handler.Store(&h)
}

func (b *stunHookBind) UsingTCPFallback() bool { return false }

func (b *stunHookBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	fns, actual, err := b.Bind.Open(port)
	if err != nil {
		return nil, 0, err
	}
	for i, fn := range fns {
		fn := fn
		fns[i] = func(packets [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
			n, err := fn(packets, sizes, eps)
			for j := 0; j < n; j++ {
				if h := b.handler.Load(); h != nil && sizes[j] > 0 && (*h)(packets[j][:sizes[j]], eps[j]) {
					sizes[j] = 0
				}
			}
			return n, err
		}
	}
	return fns, actual, nil
}

// newClassifyingClient is a WireGuard device listening on port with the STUN
// hook installed, and a P2P client whose coordinator messages go to
// toServer. It is not started: only classification runs.
func newClassifyingClient(t testing.TB, port int, toServer func(*P2PMessage)) (*P2PClient, *stunHookBind) {
	t.Helper()
	bind := &stunHookBind{Bind: conn.NewDefaultBind()}
	dev := NewDevice(tuntest.NewChannelTUN().TUN(), bind, NewLogger(LogLevelError, "classify: "))
	var priv NoisePrivateKey
	_, _ = rand.Read(priv[:])
	if err := dev.IpcSet(fmt.Sprintf("private_key=%s\nlisten_port=%d\n", hex.EncodeToString(priv[:]), port)); err != nil {
		t.Fatal(err)
	}
	if err := dev.Up(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(dev.Close)
	client := NewP2PClient(dev)
	t.Cleanup(client.Close)
	client.phase2.toServer = toServer
	client.startPhase2()
	return client, bind
}

// probeRequestOf decodes a filter-probe NatReport.
func probeRequestOf(m *P2PMessage) (*natProbeRequest, bool) {
	if m.Subtype != P2PSubtypeNatReport {
		return nil, false
	}
	r, ok := decodeNatReport(m.Payload)
	if !ok || r.Flags&natFlagFilterProbe == 0 || r.Probe == nil {
		return nil, false
	}
	return r.Probe, true
}

// testSTUNSuccess is a Binding success response (the hub's probe format).
func testSTUNSuccess(txid [12]byte, mapped netip.AddrPort) []byte {
	p := make([]byte, 32)
	binary.BigEndian.PutUint16(p[0:2], 0x0101)
	binary.BigEndian.PutUint16(p[2:4], 12)
	binary.BigEndian.PutUint32(p[4:8], p2pSTUNCookie)
	copy(p[8:20], txid[:])
	binary.BigEndian.PutUint16(p[20:22], 0x0020)
	binary.BigEndian.PutUint16(p[22:24], 8)
	p[25] = 1
	binary.BigEndian.PutUint16(p[26:28], mapped.Port()^0x2112)
	ip := mapped.Addr().Unmap().As4()
	for i := range ip {
		p[28+i] = ip[i] ^ p[4+i]
	}
	return p
}

// loopbackObserver answers padded STUN like the balancer and the hub's P1.
func loopbackObserver(t *testing.T) *net.UDPConn {
	t.Helper()
	c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	go func() {
		buf := make([]byte, 1500)
		for {
			n, src, err := c.ReadFromUDPAddrPort(buf)
			if err != nil {
				return
			}
			p := buf[:n]
			if n < p2pSTUNRequestLen || binary.BigEndian.Uint16(p[0:2]) != 1 || binary.BigEndian.Uint16(p[20:22]) != p2pSTUNPadAttr {
				continue // like the observers: unpadded requests are dropped
			}
			var txid [12]byte
			copy(txid[:], p[8:20])
			_, _ = c.WriteToUDPAddrPort(testSTUNSuccess(txid, src), src)
		}
	}()
	return c
}

// On loopback there is no NAT: the WireGuard socket's own address comes
// back from both observers (public), both filter probes arrive (EIF), and
// every answer is consumed by the hook, not WireGuard.
func TestWGNatEnvOnLoopback(t *testing.T) {
	obsA, obsB := loopbackObserver(t), loopbackObserver(t)
	probe1, probe2 := loopbackObserver(t), loopbackObserver(t)
	addr := func(c *net.UDPConn) netip.AddrPort { return c.LocalAddr().(*net.UDPAddr).AddrPort() }
	var hubObserved atomic.Pointer[netip.AddrPort]
	var probes atomic.Int32
	var client *P2PClient
	client, bind := newClassifyingClient(t, 0, func(m *P2PMessage) {
		req, ok := probeRequestOf(m)
		if !ok {
			return
		}
		probes.Add(1)
		from := probe1
		if req.Observer == 2 {
			from = probe2
		}
		dst := *hubObserved.Load()
		if req.Port != 0 {
			dst = netip.AddrPortFrom(dst.Addr(), req.Port)
		}
		_, _ = from.WriteToUDPAddrPort(testSTUNSuccess(req.Txid, dst), dst)
	})
	local := netip.AddrPortFrom(netip.MustParseAddr("127.0.0.1"), client.device.net.port)
	hubObserved.Store(&local)
	env := &wgNatEnv{c: client, bind: bind}
	in := natInputs{obsA: addr(obsA), observers: []netip.AddrPort{addr(obsB), addr(probe1), addr(probe2)}, local: local}
	r := classifyNATv2(context.Background(), env, in)
	if r.class != natV2Public || r.filter != natFilterEIF || r.obsA != local || r.obsB != local {
		t.Fatalf("loopback classified %s/%s A=%s B=%s, want public/eif at %s",
			natClassName(r.class), natFilterName(r.filter), r.obsA, r.obsB, local)
	}
	if probes.Load() != 1 {
		t.Fatalf("%d probe requests; EIF needs only the first", probes.Load())
	}
	// Rung 3b from fresh sockets also works against the real responder.
	samples := sampleAllocation(context.Background(), addr(obsA), 6, 10*time.Millisecond)
	if len(samples) != 6 {
		t.Fatalf("%d of 6 allocation samples answered", len(samples))
	}
	for _, s := range samples {
		if s.mapped.Port() != s.local {
			t.Fatalf("sample from local port %d mapped to %s", s.local, s.mapped)
		}
	}
}

// TestNatlabClassify runs inside a natlab client namespace (see
// e2e/natlab/classify.sh): the real WireGuard socket and classifier against
// the lab's observers, with the lab coordinator standing in for the hub's
// filter probes. It prints one JSON line.
func TestNatlabClassify(t *testing.T) {
	session := os.Getenv("NATLAB_SESSION")
	if session == "" {
		t.Skip("natlab driver; runs from e2e/natlab/classify.sh")
	}
	const obsA, obsB = "198.51.100.10", "198.51.100.11"
	coord := os.Getenv("NATLAB_COORD")
	if coord == "" {
		coord = obsA + ":7000"
	}
	ctl, err := net.DialTimeout("tcp", coord, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer ctl.Close()
	var ctlMu sync.Mutex
	sendCtl := func(v map[string]any) {
		b, _ := json.Marshal(v)
		ctlMu.Lock()
		_, _ = ctl.Write(append(b, '\n'))
		ctlMu.Unlock()
	}
	sendCtl(map[string]any{"t": "hello", "session": session, "role": os.Getenv("NATLAB_ROLE")})
	go func() { _, _ = bufio.NewReader(ctl).ReadString(0) }()

	lo, _ := strconv.Atoi(os.Getenv("NATLAB_PORT_LO"))
	hi, _ := strconv.Atoi(os.Getenv("NATLAB_PORT_HI"))
	port := 0
	if hi > lo {
		var b [2]byte
		_, _ = rand.Read(b[:])
		port = lo + int(binary.BigEndian.Uint16(b[:]))%(hi-lo+1)
	}
	observers := []netip.AddrPort{
		netip.MustParseAddrPort(obsB + ":3478"),
		netip.MustParseAddrPort(obsB + ":3479"),
		netip.MustParseAddrPort(obsB + ":3490"),
	}
	var hubObserved atomic.Pointer[netip.AddrPort]
	client, bind := newClassifyingClient(t, port, func(m *P2PMessage) {
		req, ok := probeRequestOf(m)
		if !ok || int(req.Observer) >= len(observers) || req.Observer == 0 {
			return
		}
		dst := hubObserved.Load()
		if dst == nil {
			return
		}
		to := *dst
		if req.Port != 0 {
			to = netip.AddrPortFrom(to.Addr(), req.Port) // the hub: own observed IP only
		}
		sendCtl(map[string]any{"t": "probe", "from": observers[req.Observer].String(), "to": to.String(),
			"txid": req.Txid[:], "fmt": "stun"})
	})
	env := &wgNatEnv{c: client, bind: bind}
	a := netip.MustParseAddrPort(obsA + ":3478")
	start := time.Now()
	// The hub knows this socket's balancer-observed mapping before any
	// classification (the balancer publishes it); learn it the same way.
	observed, ok := env.stun(context.Background(), a)
	out := map[string]any{"session": session, "profile": os.Getenv("NATLAB_PROFILE"), "listen_port": client.device.net.port}
	if ok {
		hubObserved.Store(&observed)
		localIP := defaultRouteSource("udp4", a.String())
		local, _ := netip.AddrFromSlice(localIP)
		r := classifyNATv2(context.Background(), env, natInputs{
			obsA: a, observers: observers, local: netip.AddrPortFrom(local.Unmap(), client.device.net.port)})
		out["class"], out["filter"] = natClassName(r.class), natFilterName(r.filter)
		out["obs_a"], out["obs_b"], out["samples"] = r.obsA.String(), r.obsB.String(), r.samples
		out["stride"], out["lambda"], out["win"] = r.stride, r.lambda, []uint16{r.winLo, r.winHi}
	} else {
		out["class"], out["filter"] = "unknown", "unknown"
	}
	out["ms"] = time.Since(start).Milliseconds()
	line, _ := json.Marshal(out)
	fmt.Println("NATLAB_RESULT " + string(line))
}
