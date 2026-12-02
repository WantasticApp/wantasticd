package main

// Wire formats, control messages, pacing and socket helpers shared by the
// coordinator and the peers. Lab-only: none of this is the Wantastic wire
// protocol; it only reproduces the shapes the design needs (observers, a
// relayed control channel, authenticated punches).

import (
	"bufio"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"sync"
	"syscall"
	"time"
)

// Lab address plan (identical inside every trial's isolated namespaces).
const (
	obsA      = "198.51.100.10" // observer A (the "LB")
	obsB      = "198.51.100.11" // observer B (the "hub" STUN-only address)
	obsPort   = 3478            // P1
	obsPort2  = 3479            // P2 (ADF vs APDF test)
	calibBase = 3480            // fresh port per TTL calibration step (3480..3489)
	obsPort3  = 3490            // second filter-probe port (robust 3e order)
	ctlPort   = 7000            // TCP control channel on obsA
	obsA6     = "2001:db8:ffff::10"
)

// UDP payload magics.
var (
	magicReq   = []byte("NLB1") // observer request: magic + txid(12)
	magicResp  = []byte("NLB2") // observer reply:   magic + txid(12) + "ip:port"
	magicProbe = []byte("NLB3") // unsolicited coordinator probe: magic + txid(12)
	magicPrime = []byte("NLB4") // TTL calibration prime (observer ignores it)
	magicPunch = []byte("NLP1") // punch/ack: magic + kind(1) + role(1) + seq(4) + mac(8)
)

func newTxid() []byte { b := make([]byte, 12); _, _ = rand.Read(b); return b }

func sessionKey(session string) []byte {
	s := sha256.Sum256([]byte("natlab-punch:" + session))
	return s[:]
}

func punchPacket(key []byte, kind, role byte, seq uint32) []byte {
	p := make([]byte, 0, 18)
	p = append(p, magicPunch...)
	p = append(p, kind, role)
	p = binary.BigEndian.AppendUint32(p, seq)
	m := hmac.New(sha256.New, key)
	m.Write(p)
	return append(p, m.Sum(nil)[:8]...)
}

// parsePunch returns kind and sender role when the MAC verifies.
func parsePunch(key, p []byte) (kind, role byte, ok bool) {
	if len(p) != 18 || string(p[:4]) != string(magicPunch) {
		return 0, 0, false
	}
	m := hmac.New(sha256.New, key)
	m.Write(p[:10])
	if !hmac.Equal(m.Sum(nil)[:8], p[10:]) {
		return 0, 0, false
	}
	return p[4], p[5], true
}

// Msg is one JSON line on the TCP control channel.
type Msg struct {
	T       string          `json:"t"`
	Session string          `json:"session,omitempty"`
	Role    string          `json:"role,omitempty"`
	From    string          `json:"from,omitempty"` // probe source "ip:port"
	To      string          `json:"to,omitempty"`   // probe destination "ip:port"
	Txid    []byte          `json:"txid,omitempty"`
	Fmt     string          `json:"fmt,omitempty"` // probe format: "" (NLB3) or "stun" (real client)
	T0      int64           `json:"t0,omitempty"`
	Data    json.RawMessage `json:"data,omitempty"`
}

type ctlConn struct {
	c  net.Conn
	r  *bufio.Reader
	mu sync.Mutex
}

func newCtl(c net.Conn) *ctlConn { return &ctlConn{c: c, r: bufio.NewReaderSize(c, 1<<20)} }

func (c *ctlConn) send(m Msg) error {
	b, err := json.Marshal(m)
	if err != nil {
		return err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	_, err = c.c.Write(append(b, '\n'))
	return err
}

func (c *ctlConn) recv() (Msg, error) {
	var m Msg
	line, err := c.r.ReadBytes('\n')
	if err != nil {
		return m, err
	}
	return m, json.Unmarshal(line, &m)
}

func mustJSON(v any) json.RawMessage { b, _ := json.Marshal(v); return b }

// bucket is the design's per-agent token bucket (§2.0: 100 pps, burst 20),
// refilled in 10 ms steps because sub-ms sleeps are unreliable in the VM.
type bucket struct {
	mu     sync.Mutex
	tokens float64
	rate   float64
	burst  float64
	last   time.Time
}

func newBucket(pps, burst float64) *bucket {
	return &bucket{tokens: burst, rate: pps, burst: burst, last: time.Now()}
}

func (b *bucket) take(stop <-chan struct{}) bool {
	for {
		b.mu.Lock()
		now := time.Now()
		b.tokens += now.Sub(b.last).Seconds() * b.rate
		if b.tokens > b.burst {
			b.tokens = b.burst
		}
		b.last = now
		if b.tokens >= 1 {
			b.tokens--
			b.mu.Unlock()
			return true
		}
		b.mu.Unlock()
		select {
		case <-stop:
			return false
		case <-time.After(10 * time.Millisecond):
		}
	}
}

// sock wraps a UDP socket so per-packet TTL changes are serialized with
// every other send on that socket (the lab equivalent of an IP_TTL cmsg).
type sock struct {
	idx  int
	c    *net.UDPConn
	mu   sync.Mutex
	ttl  int
	port int
}

func (s *sock) sendTTL(ttl int, dst *net.UDPAddr, p []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if ttl <= 0 {
		ttl = 64
	}
	if ttl != s.ttl {
		rc, err := s.c.SyscallConn()
		if err != nil {
			return err
		}
		var serr error
		if err := rc.Control(func(fd uintptr) {
			if dst.IP.To4() != nil {
				serr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_TTL, ttl)
			} else {
				serr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, syscall.IPV6_UNICAST_HOPS, ttl)
			}
		}); err != nil {
			return err
		}
		if serr != nil {
			return serr
		}
		s.ttl = ttl
	}
	_, err := s.c.WriteToUDP(p, dst)
	return err
}

func listenUDP(network string, port int) (*net.UDPConn, error) {
	return net.ListenUDP(network, &net.UDPAddr{Port: port})
}

// listenInRange binds a UDP socket to a random free port in [lo,hi].
func listenInRange(lo, hi int) (*net.UDPConn, int, error) {
	if lo <= 0 || hi < lo {
		c, err := listenUDP("udp", 0)
		if err != nil {
			return nil, 0, err
		}
		return c, c.LocalAddr().(*net.UDPAddr).Port, nil
	}
	var last error
	for i := 0; i < 64; i++ {
		p := lo + int(randUint32()%uint32(hi-lo+1))
		c, err := listenUDP("udp", p)
		if err == nil {
			return c, p, nil
		}
		last = err
	}
	return nil, 0, fmt.Errorf("no free port in %d-%d: %v", lo, hi, last)
}

func randUint32() uint32 { var b [4]byte; _, _ = rand.Read(b[:]); return binary.BigEndian.Uint32(b[:]) }

func udpAddr(s string) *net.UDPAddr {
	a, err := net.ResolveUDPAddr("udp", s)
	if err != nil {
		return nil
	}
	return a
}

// Real STUN (RFC 8489) for the wantasticd classifier driver
// (internal/device/wireguard-go/device TestNatlabClassify): its requests carry
// the Wantastic padding attribute 0xc057, as the balancer and the hub's
// observer require, and the hub's filter probe is a Binding success response
// carrying the client's transaction ID.
const (
	stunCookie  = 0x2112a442
	stunPadAttr = 0xc057
)

// stunPaddedRequest returns the transaction ID of a padded Binding request.
func stunPaddedRequest(p []byte) ([]byte, bool) {
	if len(p) < 24 || p[0] != 0 || p[1] != 1 || binary.BigEndian.Uint32(p[4:8]) != stunCookie ||
		int(binary.BigEndian.Uint16(p[2:4])) != len(p)-20 {
		return nil, false
	}
	for pos := 20; pos+4 <= len(p); {
		kind := binary.BigEndian.Uint16(p[pos : pos+2])
		n := int(binary.BigEndian.Uint16(p[pos+2 : pos+4]))
		if kind == stunPadAttr {
			return p[8:20], true
		}
		pos += 4 + (n+3)&^3
	}
	return nil, false
}

// stunSuccess is a Binding success response with XOR-MAPPED-ADDRESS (IPv4).
func stunSuccess(txid []byte, mapped *net.UDPAddr) []byte {
	ip4 := mapped.IP.To4()
	if ip4 == nil || len(txid) != 12 {
		return nil
	}
	p := make([]byte, 32)
	binary.BigEndian.PutUint16(p[0:2], 0x0101)
	binary.BigEndian.PutUint16(p[2:4], 12)
	binary.BigEndian.PutUint32(p[4:8], stunCookie)
	copy(p[8:20], txid)
	binary.BigEndian.PutUint16(p[20:22], 0x0020)
	binary.BigEndian.PutUint16(p[22:24], 8)
	p[25] = 1
	binary.BigEndian.PutUint16(p[26:28], uint16(mapped.Port)^uint16(stunCookie>>16))
	for i := 0; i < 4; i++ {
		p[28+i] = ip4[i] ^ p[4+i]
	}
	return p
}
