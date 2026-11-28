package conn

import (
	"context"
	"encoding/binary"
	"net/netip"
	"testing"
	"time"
)

type stunSent struct {
	request []byte
	server  netip.AddrPort
}

type stunTestBind struct{ sent chan stunSent }

func (b *stunTestBind) Open(uint16) ([]ReceiveFunc, uint16, error) { return nil, 0, nil }
func (b *stunTestBind) Close() error                               { return nil }
func (b *stunTestBind) SetMark(uint32) error                       { return nil }
func (b *stunTestBind) BatchSize() int                             { return 1 }
func (b *stunTestBind) ParseEndpoint(s string) (Endpoint, error) {
	return (&StdNetBind{}).ParseEndpoint(s)
}
func (b *stunTestBind) Send(bufs [][]byte, ep Endpoint) error {
	server, err := netip.ParseAddrPort(ep.DstToString())
	if err != nil {
		return err
	}
	b.sent <- stunSent{append([]byte(nil), bufs[0]...), server}
	return nil
}

func stunResponse(request []byte, mapped netip.AddrPort) []byte {
	address := mapped.Addr()
	length := 8
	family := byte(1)
	if address.Is6() {
		length, family = 20, 2
	}
	packet := make([]byte, 24+length)
	binary.BigEndian.PutUint16(packet[:2], 0x0101)
	binary.BigEndian.PutUint16(packet[2:4], uint16(4+length))
	copy(packet[4:20], request[4:20])
	binary.BigEndian.PutUint16(packet[20:22], 0x0020)
	binary.BigEndian.PutUint16(packet[22:24], uint16(length))
	packet[25] = family
	binary.BigEndian.PutUint16(packet[26:28], mapped.Port()^uint16(stunCookie>>16))
	if family == 1 {
		raw := address.As4()
		for i := range raw {
			packet[28+i] = raw[i] ^ packet[4+i]
		}
	} else {
		raw := address.As16()
		for i := range raw {
			packet[28+i] = raw[i] ^ packet[4+i]
		}
	}
	return packet
}

func TestSTUNProbeSameBindAndSourceValidation(t *testing.T) {
	for _, mapped := range []netip.AddrPort{
		netip.MustParseAddrPort("203.0.113.7:41321"),
		netip.MustParseAddrPort("[2001:db8::1234]:41322"),
	} {
		t.Run(mapped.String(), func(t *testing.T) {
			bind := &stunTestBind{sent: make(chan stunSent, 1)}
			probe := NewSTUNProbe(bind)
			server := netip.MustParseAddrPort("192.0.2.10:3478")
			ctx, cancel := context.WithTimeout(context.Background(), time.Second)
			defer cancel()
			result := make(chan netip.AddrPort, 1)
			go func() {
				addr, _ := probe.Probe(ctx, server)
				result <- addr
			}()
			request := (<-bind.sent).request
			if len(request) != 20 || binary.BigEndian.Uint16(request[:2]) != 1 {
				t.Fatal("invalid Binding request")
			}
			response := stunResponse(request, mapped)
			wrong, _ := bind.ParseEndpoint("192.0.2.11:3478")
			if probe.HandlePacket(response, wrong) {
				t.Fatal("accepted wrong source")
			}
			response[8] ^= 1
			from, _ := bind.ParseEndpoint(server.String())
			if probe.HandlePacket(response, from) {
				t.Fatal("accepted wrong transaction")
			}
			response[8] ^= 1
			if !probe.HandlePacket(response, from) {
				t.Fatal("rejected valid response")
			}
			if got := <-result; got != mapped {
				t.Fatalf("got %v, want %v", got, mapped)
			}
			if probe.HandlePacket(response, from) {
				t.Fatal("accepted expired transaction")
			}
		})
	}
}

func TestSTUNProbeTimeout(t *testing.T) {
	bind := &stunTestBind{sent: make(chan stunSent, 1)}
	probe := NewSTUNProbe(bind)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Millisecond)
	defer cancel()
	if _, err := probe.Probe(ctx, netip.MustParseAddrPort("192.0.2.10:3478")); err != context.DeadlineExceeded {
		t.Fatalf("got %v, want deadline exceeded", err)
	}
	if len(probe.pending) != 0 {
		t.Fatal("timed-out transaction retained")
	}
}

func TestSTUNProbeCompare(t *testing.T) {
	first := netip.MustParseAddrPort("192.0.2.10:3478")
	second := netip.MustParseAddrPort("192.0.2.11:3478")
	for _, tc := range []struct {
		name         string
		secondMapped netip.AddrPort
		dropSecond   bool
		want         STUNMappingClass
	}{
		{"stable", netip.MustParseAddrPort("203.0.113.5:41000"), false, STUNMappingStable},
		{"destination-dependent", netip.MustParseAddrPort("203.0.113.5:41001"), false, STUNMappingDestinationDependent},
		{"unknown-timeout", netip.AddrPort{}, true, STUNMappingUnknown},
	} {
		t.Run(tc.name, func(t *testing.T) {
			bind := &stunTestBind{sent: make(chan stunSent, 2)}
			probe := NewSTUNProbe(bind)
			ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
			defer cancel()
			finished := make(chan STUNComparison, 1)
			go func() { finished <- probe.Compare(ctx, first, second) }()
			for i := 0; i < 2; i++ {
				sent := <-bind.sent
				if tc.dropSecond && sent.server == second {
					continue
				}
				mapped := netip.MustParseAddrPort("203.0.113.5:41000")
				if sent.server == second {
					mapped = tc.secondMapped
				}
				from, _ := bind.ParseEndpoint(sent.server.String())
				if !probe.HandlePacket(stunResponse(sent.request, mapped), from) {
					t.Fatal("valid response rejected")
				}
			}
			result := <-finished
			if result.Class != tc.want {
				t.Fatalf("class=%v want=%v, errors=%v/%v", result.Class, tc.want, result.FirstErr, result.SecondErr)
			}
			if tc.dropSecond && result.SecondErr == nil {
				t.Fatal("timeout not reported")
			}
			if result.First != netip.MustParseAddrPort("203.0.113.5:41000") {
				t.Fatalf("first=%v", result.First)
			}
		})
	}
	bind := &stunTestBind{sent: make(chan stunSent, 2)}
	result := NewSTUNProbe(bind).Compare(context.Background(), first, first)
	if result.Class != STUNMappingUnknown || result.FirstErr == nil || len(bind.sent) != 0 {
		t.Fatalf("same-server comparison should be rejected without traffic: %+v", result)
	}
}
