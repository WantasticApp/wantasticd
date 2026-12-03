package device

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"math/rand/v2"
	"net"
	"net/netip"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
)

// Pings from inside the app extension. A packet tunnel provider's own
// sockets are not routed into its own utun, so an echo to an overlay address
// from a host ICMP socket leaves through the physical interface and is never
// answered. Embedded, the core sends echoes straight into WireGuard instead
// and takes the replies off the TUN write path before they reach the fd.

// tunnelPings routes echo replies arriving from the tunnel to the ping
// connection that sent the request, by ICMP identifier.
type tunnelPings struct {
	n     atomic.Int32 // open connections; the write path skips the lock at 0
	mu    sync.Mutex
	conns map[uint16]*tunnelPingConn
	next  uint16

	// For the diagnostics: echoes handed to WireGuard, echoes it had no
	// peer for, and replies taken off the TUN.
	sent, unrouted, replies atomic.Uint64
}

// EmbeddedPingStats counts the core's own pings since embedded mode
// started: echoes sent into WireGuard, echoes with no peer to take them,
// and replies received. Zeros outside embedded mode.
func EmbeddedPingStats() (sent, unrouted, replies uint64) {
	h := embedded.Load()
	if h == nil {
		return 0, 0, 0
	}
	return h.pings.sent.Load(), h.pings.unrouted.Load(), h.pings.replies.Load()
}

// register reserves an identifier for c that no other open connection uses.
func (p *tunnelPings) register(c *tunnelPingConn) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.conns == nil {
		p.conns = map[uint16]*tunnelPingConn{}
		p.next = uint16(rand.N(1 << 16))
	}
	for range 1 << 16 {
		p.next++
		if _, used := p.conns[p.next]; !used {
			c.id = p.next
			p.conns[c.id] = c
			p.n.Add(1)
			return nil
		}
	}
	return errors.New("no free ICMP identifier")
}

func (p *tunnelPings) unregister(c *tunnelPingConn) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.conns[c.id] == c {
		delete(p.conns, c.id)
		p.n.Add(-1)
	}
}

// take hands pkt to the ping connection it answers and reports whether it
// did; the packet is then not written to the TUN.
func (p *tunnelPings) take(pkt []byte) bool {
	if p.n.Load() == 0 || len(pkt) < header.IPv4MinimumSize || pkt[0]>>4 != 4 {
		return false
	}
	ihl := int(pkt[0]&0x0f) * 4
	total := int(binary.BigEndian.Uint16(pkt[2:4]))
	if ihl < header.IPv4MinimumSize || total > len(pkt) || total < ihl+header.ICMPv4MinimumSize ||
		pkt[9] != uint8(header.ICMPv4ProtocolNumber) {
		return false
	}
	icmp := pkt[ihl:total]
	if header.ICMPv4(icmp).Type() != header.ICMPv4EchoReply {
		return false
	}
	p.mu.Lock()
	c := p.conns[binary.BigEndian.Uint16(icmp[4:6])]
	p.mu.Unlock()
	if c == nil || netip.AddrFrom4([4]byte(pkt[12:16])) != c.remote {
		return false
	}
	p.replies.Add(1)
	c.deliver(icmp)
	return true
}

// DialTunnelPing opens an ICMP echo connection ("ping4" and an IPv4
// address) that goes through WireGuard rather than the host's sockets, for
// the ping API in embedded mode. Writes take an ICMP echo request, reads
// return the echo replies, as with an unprivileged ICMP socket.
func (d *Device) DialTunnelPing(_ context.Context, network, address string) (net.Conn, error) {
	h := embedded.Load()
	if h == nil {
		return nil, errors.New("tunnel pings are only sent from inside the app extension")
	}
	if network != "ping4" {
		return nil, fmt.Errorf("%s: only IPv4 pings are supported", network)
	}
	remote, err := netip.ParseAddr(address)
	if err != nil || !remote.Unmap().Is4() {
		return nil, fmt.Errorf("%s: not an IPv4 address", address)
	}
	var local netip.Addr
	d.mu.RLock()
	for _, p := range d.config.Interface.Addresses {
		if p.Addr().Is4() {
			local = p.Addr()
			break
		}
	}
	d.mu.RUnlock()
	if !local.IsValid() {
		return nil, errors.New("the tunnel has no IPv4 address")
	}
	c := &tunnelPingConn{
		pings:   &h.pings,
		send:    d.injectOutbound,
		local:   local,
		remote:  remote.Unmap(),
		replies: make(chan []byte, 32),
		closed:  make(chan struct{}),
	}
	if err := h.pings.register(c); err != nil {
		return nil, err
	}
	return c, nil
}

// tunnelPingConn is one DialTunnelPing connection. Requests carry its
// reserved identifier on the wire; reads give the caller's back.
type tunnelPingConn struct {
	pings         *tunnelPings
	send          func([]byte) bool
	id            uint16
	local, remote netip.Addr

	mu       sync.Mutex
	callerID uint16
	deadline time.Time

	replies   chan []byte
	closed    chan struct{}
	closeOnce sync.Once
}

func (c *tunnelPingConn) deliver(icmp []byte) {
	reply := append([]byte(nil), icmp...)
	c.mu.Lock()
	binary.BigEndian.PutUint16(reply[4:6], c.callerID)
	c.mu.Unlock()
	header.ICMPv4(reply).SetChecksum(0)
	header.ICMPv4(reply).SetChecksum(^checksum(reply))
	select {
	case c.replies <- reply:
	default: // the reader is behind; a lost reply counts as lost
	}
}

// Write sends one ICMP echo request to the remote address.
func (c *tunnelPingConn) Write(b []byte) (int, error) {
	select {
	case <-c.closed:
		return 0, net.ErrClosed
	default:
	}
	if len(b) < header.ICMPv4MinimumSize || header.ICMPv4(b).Type() != header.ICMPv4Echo {
		return 0, errors.New("not an ICMP echo request")
	}
	pkt := make([]byte, header.IPv4MinimumSize+len(b))
	ip := header.IPv4(pkt)
	ip.Encode(&header.IPv4Fields{
		TotalLength: uint16(len(pkt)),
		ID:          uint16(rand.N(1 << 16)),
		TTL:         64,
		Protocol:    uint8(header.ICMPv4ProtocolNumber),
		SrcAddr:     tcpip.AddrFrom4(c.local.As4()),
		DstAddr:     tcpip.AddrFrom4(c.remote.As4()),
	})
	ip.SetChecksum(^ip.CalculateChecksum())
	icmp := header.ICMPv4(pkt[header.IPv4MinimumSize:])
	copy(icmp, b)
	c.mu.Lock()
	c.callerID = binary.BigEndian.Uint16(b[4:6])
	c.mu.Unlock()
	binary.BigEndian.PutUint16(icmp[4:6], c.id)
	icmp.SetChecksum(0)
	icmp.SetChecksum(^checksum(icmp))
	if !c.send(pkt) {
		c.pings.unrouted.Add(1)
		return 0, fmt.Errorf("no tunnel peer for %s", c.remote)
	}
	c.pings.sent.Add(1)
	return len(b), nil
}

// Read returns the next echo reply (ICMP header and body).
func (c *tunnelPingConn) Read(b []byte) (int, error) {
	c.mu.Lock()
	deadline := c.deadline
	c.mu.Unlock()
	var timeout <-chan time.Time
	if !deadline.IsZero() {
		t := time.NewTimer(time.Until(deadline))
		defer t.Stop()
		timeout = t.C
	}
	select {
	case r := <-c.replies:
		return copy(b, r), nil
	case <-c.closed:
		return 0, net.ErrClosed
	case <-timeout:
		return 0, os.ErrDeadlineExceeded
	}
}

func (c *tunnelPingConn) Close() error {
	c.closeOnce.Do(func() {
		c.pings.unregister(c)
		close(c.closed)
	})
	return nil
}

func (c *tunnelPingConn) LocalAddr() net.Addr  { return &net.IPAddr{IP: c.local.AsSlice()} }
func (c *tunnelPingConn) RemoteAddr() net.Addr { return &net.IPAddr{IP: c.remote.AsSlice()} }

func (c *tunnelPingConn) SetDeadline(t time.Time) error { return c.SetReadDeadline(t) }

// SetReadDeadline applies to reads that start after it; writes never block.
func (c *tunnelPingConn) SetReadDeadline(t time.Time) error {
	c.mu.Lock()
	c.deadline = t
	c.mu.Unlock()
	return nil
}

func (c *tunnelPingConn) SetWriteDeadline(time.Time) error { return nil }
