package device

import (
	"context"
	"encoding/binary"
	"net/netip"
	"testing"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
)

type stunBindFake struct{ sent chan []byte }

func (*stunBindFake) Open(uint16) ([]conn.ReceiveFunc, uint16, error) { return nil, 0, nil }
func (*stunBindFake) Close() error                                    { return nil }
func (*stunBindFake) SetMark(uint32) error                            { return nil }
func (*stunBindFake) BatchSize() int                                  { return 1 }
func (*stunBindFake) ParseEndpoint(s string) (conn.Endpoint, error) {
	return conn.NewStdNetBind().ParseEndpoint(s)
}
func (b *stunBindFake) Send(bufs [][]byte, _ conn.Endpoint) error {
	b.sent <- append([]byte(nil), bufs[0]...)
	return nil
}

func TestFallbackBindOptInSTUNDemuxPreservesWireGuard(t *testing.T) {
	inner := &stunBindFake{sent: make(chan []byte, 1)}
	b := newFallbackBind(inner)
	server := netip.MustParseAddrPort("192.0.2.10:3478")
	from, err := inner.ParseEndpoint(server.String())
	if err != nil {
		t.Fatal(err)
	}
	probe := b.EnableSTUNProbe()
	if probe != b.EnableSTUNProbe() {
		t.Fatal("probe registration was not idempotent")
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	result := make(chan netip.AddrPort, 1)
	go func() {
		mapped, _ := probe.Probe(ctx, server)
		result <- mapped
	}()
	request := <-inner.sent
	response := make([]byte, 32)
	binary.BigEndian.PutUint16(response[:2], 0x0101)
	binary.BigEndian.PutUint16(response[2:4], 12)
	copy(response[4:20], request[4:20])
	binary.BigEndian.PutUint16(response[20:22], 0x0020)
	binary.BigEndian.PutUint16(response[22:24], 8)
	response[25] = 1
	binary.BigEndian.PutUint16(response[26:28], 41000^0x2112)
	ip := [4]byte{203, 0, 113, 4}
	for i := range ip {
		response[28+i] = ip[i] ^ response[4+i]
	}

	packet := make([][]byte, 1)
	packet[0] = make([]byte, 128)
	sizes := make([]int, 1)
	eps := make([]conn.Endpoint, 1)
	wrapped := b.watchUDP(func(bufs [][]byte, lengths []int, endpoints []conn.Endpoint) (int, error) {
		lengths[0] = copy(bufs[0], response)
		endpoints[0] = from
		return 1, nil
	})
	if n, err := wrapped(packet, sizes, eps); err != nil || n != 1 || sizes[0] != 0 {
		t.Fatalf("STUN response not consumed: n=%d size=%d err=%v", n, sizes[0], err)
	}
	if got := <-result; got != netip.MustParseAddrPort("203.0.113.4:41000") {
		t.Fatalf("wrong STUN mapping: %v", got)
	}

	wg := wgPacket(wgMessageResponse, 92)
	wgReceive := b.watchUDP(func(bufs [][]byte, lengths []int, endpoints []conn.Endpoint) (int, error) {
		lengths[0] = copy(bufs[0], wg)
		endpoints[0] = from
		return 1, nil
	})
	if n, err := wgReceive(packet, sizes, eps); err != nil || n != 1 || sizes[0] != len(wg) {
		t.Fatalf("WireGuard packet changed: n=%d size=%d err=%v", n, sizes[0], err)
	}
}
