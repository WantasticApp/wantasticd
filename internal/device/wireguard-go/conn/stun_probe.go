package conn

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"net/netip"
	"sync"
	"time"
)

// STUNProbe sends Binding requests through the already-open WireGuard Bind.
// The caller must feed received datagrams to HandlePacket before WireGuard's
// packet decoder. It does not open a second socket or change the Bind's port.
type STUNProbe struct {
	bind    Bind
	mu      sync.Mutex
	pending map[[12]byte]stunPending
}

type stunPending struct {
	server netip.AddrPort
	result chan netip.AddrPort
}

const stunCookie = 0x2112a442

// STUNMappingClass describes the two observations from independent servers.
// A single response, including one that times out, cannot establish stability.
type STUNMappingClass uint8

const (
	STUNMappingUnknown STUNMappingClass = iota
	STUNMappingStable
	STUNMappingDestinationDependent
)

type STUNComparison struct {
	Class               STUNMappingClass
	First, Second       netip.AddrPort
	FirstErr, SecondErr error
}

func NewSTUNProbe(bind Bind) *STUNProbe {
	return &STUNProbe{bind: bind, pending: make(map[[12]byte]stunPending)}
}

// Compare sends one Binding request to each of two different server IPs on
// the same Bind. It makes no retry and performs no work until explicitly
// called. Both observations must succeed before a mapping class is assigned.
func (p *STUNProbe) Compare(ctx context.Context, first, second netip.AddrPort) STUNComparison {
	var result STUNComparison
	if !first.IsValid() || first.Port() == 0 || !second.IsValid() || second.Port() == 0 ||
		first.Addr().Unmap() == second.Addr().Unmap() {
		result.FirstErr = errors.New("STUN comparison requires two distinct server IPs")
		return result
	}
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		result.First, result.FirstErr = p.Probe(ctx, first)
	}()
	go func() {
		defer wg.Done()
		result.Second, result.SecondErr = p.Probe(ctx, second)
	}()
	wg.Wait()
	if result.FirstErr == nil && result.SecondErr == nil {
		if result.First == result.Second {
			result.Class = STUNMappingStable
		} else {
			result.Class = STUNMappingDestinationDependent
		}
	}
	return result
}

// Probe sends exactly one 20-byte Binding request. A caller can probe two
// independent servers with two calls to compare destination-dependent maps.
func (p *STUNProbe) Probe(ctx context.Context, server netip.AddrPort) (netip.AddrPort, error) {
	if !server.IsValid() || server.Port() == 0 {
		return netip.AddrPort{}, errors.New("invalid STUN server")
	}
	if err := ctx.Err(); err != nil {
		return netip.AddrPort{}, err
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	endpoint, err := p.bind.ParseEndpoint(server.String())
	if err != nil {
		return netip.AddrPort{}, err
	}
	var tx [12]byte
	if _, err = rand.Read(tx[:]); err != nil {
		return netip.AddrPort{}, err
	}
	result := make(chan netip.AddrPort, 1)
	p.mu.Lock()
	if len(p.pending) >= 2 {
		p.mu.Unlock()
		return netip.AddrPort{}, errors.New("too many simultaneous STUN probes")
	}
	p.pending[tx] = stunPending{server: server, result: result}
	p.mu.Unlock()
	defer func() {
		p.mu.Lock()
		delete(p.pending, tx)
		p.mu.Unlock()
	}()
	request := make([]byte, 20)
	binary.BigEndian.PutUint16(request[:2], 0x0001) // Binding request
	binary.BigEndian.PutUint32(request[4:8], stunCookie)
	copy(request[8:], tx[:])
	if err := p.bind.Send([][]byte{request}, endpoint); err != nil {
		return netip.AddrPort{}, err
	}
	select {
	case addr := <-result:
		return addr, nil
	case <-ctx.Done():
		return netip.AddrPort{}, ctx.Err()
	}
}

// HandlePacket consumes only a valid Binding success response whose random
// transaction ID and sender match an outstanding request. All other packets
// remain available to the normal WireGuard receive path.
func (p *STUNProbe) HandlePacket(packet []byte, from Endpoint) bool {
	if len(packet) < 20 || binary.BigEndian.Uint16(packet[:2]) != 0x0101 ||
		binary.BigEndian.Uint32(packet[4:8]) != stunCookie || from == nil {
		return false
	}
	length := int(binary.BigEndian.Uint16(packet[2:4]))
	if length%4 != 0 || length != len(packet)-20 || length > 548 {
		return false
	}
	var tx [12]byte
	copy(tx[:], packet[8:20])
	p.mu.Lock()
	pending, ok := p.pending[tx]
	p.mu.Unlock()
	if !ok {
		return false
	}
	source, err := netip.ParseAddrPort(from.DstToString())
	if err != nil || source.Addr().Unmap() != pending.server.Addr().Unmap() || source.Port() != pending.server.Port() {
		return false
	}
	addr, ok := parseSTUNXORMapped(packet[:20+length])
	if !ok {
		return false
	}
	select {
	case pending.result <- addr:
	default:
	}
	return true
}

func parseSTUNXORMapped(packet []byte) (netip.AddrPort, bool) {
	for pos := 20; pos+4 <= len(packet); {
		kind := binary.BigEndian.Uint16(packet[pos : pos+2])
		n := int(binary.BigEndian.Uint16(packet[pos+2 : pos+4]))
		pos += 4
		if n > len(packet)-pos {
			return netip.AddrPort{}, false
		}
		if kind == 0x0020 && n >= 8 && packet[pos] == 0 {
			port := binary.BigEndian.Uint16(packet[pos+2:pos+4]) ^ uint16(stunCookie>>16)
			if port == 0 {
				return netip.AddrPort{}, false
			}
			switch packet[pos+1] {
			case 1:
				if n != 8 {
					return netip.AddrPort{}, false
				}
				var raw [4]byte
				for i := range raw {
					raw[i] = packet[pos+4+i] ^ packet[4+i]
				}
				return netip.AddrPortFrom(netip.AddrFrom4(raw), port), true
			case 2:
				if n != 20 {
					return netip.AddrPort{}, false
				}
				var raw [16]byte
				for i := range raw {
					raw[i] = packet[pos+4+i] ^ packet[4+i]
				}
				return netip.AddrPortFrom(netip.AddrFrom16(raw), port), true
			}
		}
		pos += (n + 3) &^ 3
	}
	return netip.AddrPort{}, false
}
