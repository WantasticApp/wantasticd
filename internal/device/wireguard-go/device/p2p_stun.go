package device

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
)

// STUN for NAT classification (design §2 Rung 3). Requests carry the
// Wantastic padding attribute so they are never smaller than the reply: the
// balancer and the hub's observer answer nothing else (anti-amplification,
// ISPApp-TunnelHub internal/p2pstun AttrPadding). Answers come back on the
// WireGuard socket; the bind hands them to handle before WireGuard sees
// them. conn.STUNProbe sends bare 20-byte requests, which neither observer
// answers, so it is not used here.
const (
	p2pSTUNPadAttr    = 0xc057 // internal/p2pstun.AttrPadding in the hub repo
	p2pSTUNRequestLen = 48
	p2pSTUNCookie     = 0x2112a442
	// p2pSTUNTimeout is one request's wait; each observer gets one retry.
	p2pSTUNTimeout = time.Second
	// p2pFilterProbeWait is how long a Rung 3e probe may take: the request
	// crosses the balancer to the hub, the probe comes straight back.
	p2pFilterProbeWait = 1500 * time.Millisecond
	// p2pSTUNMaxPending bounds outstanding transactions.
	p2pSTUNMaxPending = 16
)

// p2pSocketControl runs on every socket classification opens itself (the
// Rung 3b samples and the egress check), before bind or connect: the
// embedding host's protect hook, so they leave on the physical network like
// the WireGuard socket. Unset on the daemon.
var p2pSocketControl atomic.Pointer[func(network, address string, c syscall.RawConn) error]

// SetP2PSocketControl installs that hook (Android: sockprotect.Control, as
// for the WireGuard bind); nil removes it.
func SetP2PSocketControl(fn func(network, address string, c syscall.RawConn) error) {
	if fn == nil {
		p2pSocketControl.Store(nil)
		return
	}
	p2pSocketControl.Store(&fn)
}

func p2pControl() func(network, address string, c syscall.RawConn) error {
	if fn := p2pSocketControl.Load(); fn != nil {
		return *fn
	}
	return nil
}

// P2PSTUNBind is a Bind that hands received datagrams to the P2P client's
// STUN matcher before WireGuard decodes them, and says when the hub link runs
// over the TCP fallback (internal/device's fallbackBind). Without it the
// client never classifies and reports its NAT as unknown.
type P2PSTUNBind interface {
	SetP2PSTUNHandler(handler func(packet []byte, from conn.Endpoint) bool)
	UsingTCPFallback() bool
}

func p2pSTUNRequest(txid [12]byte) []byte {
	p := make([]byte, p2pSTUNRequestLen)
	binary.BigEndian.PutUint16(p[0:2], 0x0001) // Binding request
	binary.BigEndian.PutUint16(p[2:4], p2pSTUNRequestLen-20)
	binary.BigEndian.PutUint32(p[4:8], p2pSTUNCookie)
	copy(p[8:20], txid[:])
	binary.BigEndian.PutUint16(p[20:22], p2pSTUNPadAttr)
	binary.BigEndian.PutUint16(p[22:24], p2pSTUNRequestLen-24)
	return p
}

// parseP2PSTUNResponse reads a Binding success response (or a Rung 3e
// probe, which has the same format): its transaction ID and
// XOR-MAPPED-ADDRESS.
func parseP2PSTUNResponse(p []byte) (txid [12]byte, mapped netip.AddrPort, ok bool) {
	if len(p) < 20 || len(p) > 548 || binary.BigEndian.Uint16(p[0:2]) != 0x0101 ||
		binary.BigEndian.Uint32(p[4:8]) != p2pSTUNCookie {
		return txid, mapped, false
	}
	length := int(binary.BigEndian.Uint16(p[2:4]))
	if length%4 != 0 || length != len(p)-20 {
		return txid, mapped, false
	}
	copy(txid[:], p[8:20])
	for pos := 20; pos+4 <= len(p); {
		kind := binary.BigEndian.Uint16(p[pos : pos+2])
		n := int(binary.BigEndian.Uint16(p[pos+2 : pos+4]))
		pos += 4
		if n > len(p)-pos {
			return txid, mapped, false
		}
		if kind == 0x0020 && n >= 8 && p[pos] == 0 {
			port := binary.BigEndian.Uint16(p[pos+2:pos+4]) ^ uint16(p2pSTUNCookie>>16)
			raw := make([]byte, n-4)
			if (p[pos+1] == 1 && n != 8) || (p[pos+1] == 2 && n != 20) || port == 0 {
				return txid, mapped, false
			}
			for i := range raw {
				raw[i] = p[pos+4+i] ^ p[4+i]
			}
			addr, ok := netip.AddrFromSlice(raw)
			if !ok {
				return txid, mapped, false
			}
			return txid, netip.AddrPortFrom(addr.Unmap(), port), true
		}
		pos += (n + 3) &^ 3
	}
	return txid, mapped, false
}

func p2pNewTxid() [12]byte {
	var txid [12]byte
	_, _ = rand.Read(txid[:])
	return txid
}

// p2pSTUN matches STUN answers and filter probes arriving on the WireGuard
// socket to outstanding transactions, by transaction ID and source.
type p2pSTUN struct {
	mu      sync.Mutex
	pending map[[12]byte]p2pSTUNPending
}

type p2pSTUNPending struct {
	from   netip.AddrPort
	result chan netip.AddrPort
}

// expect registers txid from source; the returned func unregisters it. It
// fails when too many transactions are outstanding.
func (s *p2pSTUN) expect(txid [12]byte, from netip.AddrPort) (<-chan netip.AddrPort, func(), bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.pending == nil {
		s.pending = make(map[[12]byte]p2pSTUNPending)
	}
	if len(s.pending) >= p2pSTUNMaxPending {
		return nil, func() {}, false
	}
	ch := make(chan netip.AddrPort, 1)
	s.pending[txid] = p2pSTUNPending{from: from, result: ch}
	return ch, func() {
		s.mu.Lock()
		delete(s.pending, txid)
		s.mu.Unlock()
	}, true
}

// handle consumes a datagram that answers an outstanding transaction from
// the expected source. Everything else stays with WireGuard.
func (s *p2pSTUN) handle(packet []byte, from conn.Endpoint) bool {
	if len(packet) < 20 || packet[0] != 0x01 || packet[1] != 0x01 || from == nil {
		return false
	}
	txid, mapped, ok := parseP2PSTUNResponse(packet)
	if !ok {
		return false
	}
	source, err := netip.ParseAddrPort(from.DstToString())
	if err != nil {
		return false
	}
	s.mu.Lock()
	pending, ok := s.pending[txid]
	s.mu.Unlock()
	if !ok || pending.from.Addr().Unmap() != source.Addr().Unmap() || pending.from.Port() != source.Port() {
		return false
	}
	select {
	case pending.result <- mapped:
	default:
	}
	return true
}

// wait returns the first answer on ch, or false after d or when ctx ends.
func p2pSTUNWait(ctx context.Context, ch <-chan netip.AddrPort, d time.Duration) (netip.AddrPort, bool) {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case a := <-ch:
		return a, true
	case <-timer.C:
	case <-ctx.Done():
	}
	return netip.AddrPort{}, false
}

// p2pAllocSample is one Rung 3b observation: when the request left, from
// which local port, and the mapping the observer saw.
type p2pAllocSample struct {
	at     time.Time
	local  uint16
	mapped netip.AddrPort
}

// sampleAllocation is Rung 3b: n fresh UDP sockets, one request each, sent
// spacing apart from one goroutine, then closed. It never touches the
// WireGuard socket.
func sampleAllocation(ctx context.Context, server netip.AddrPort, n int, spacing time.Duration) []p2pAllocSample {
	type sock struct {
		c    *net.UDPConn
		txid [12]byte
		at   time.Time
	}
	network := "udp4"
	if server.Addr().Is6() {
		network = "udp6"
	}
	socks := make([]sock, 0, n)
	defer func() {
		for _, s := range socks {
			s.c.Close()
		}
	}()
	for i := 0; i < n && ctx.Err() == nil; i++ {
		if i > 0 {
			time.Sleep(spacing)
		}
		lc := net.ListenConfig{Control: p2pControl()}
		pc, err := lc.ListenPacket(ctx, network, ":0")
		if err != nil {
			continue
		}
		c := pc.(*net.UDPConn)
		s := sock{c: c, txid: p2pNewTxid(), at: time.Now()}
		if _, err := c.WriteToUDPAddrPort(p2pSTUNRequest(s.txid), server); err != nil {
			c.Close()
			continue
		}
		socks = append(socks, s)
	}
	deadline := time.Now().Add(p2pSTUNTimeout)
	out := make([]p2pAllocSample, 0, len(socks))
	buf := make([]byte, 1500)
	for _, s := range socks {
		_ = s.c.SetReadDeadline(deadline)
		for {
			m, from, err := s.c.ReadFromUDPAddrPort(buf)
			if err != nil {
				break
			}
			txid, mapped, ok := parseP2PSTUNResponse(buf[:m])
			if !ok || txid != s.txid || from.Addr().Unmap() != server.Addr().Unmap() || from.Port() != server.Port() {
				continue
			}
			out = append(out, p2pAllocSample{at: s.at, local: uint16(s.c.LocalAddr().(*net.UDPAddr).Port), mapped: mapped})
			break
		}
	}
	return out
}
