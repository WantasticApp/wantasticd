package device

import (
	"fmt"
	"net"
	"testing"
	"time"
)

func TestP2PControlNoiseTransportRoundTrip(t *testing.T) {
	goroutineLeakCheck(t)
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[1].dev, mustSinglePeer(t, pair[1].dev).handshake.remoteStatic)
	pair[1].dev.p2pClient.Store(client)
	pair.Send(t, Ping, nil)

	want := &P2PMessage{Subtype: P2PSubtypePeerList, TargetID: 42, Payload: []byte{1, 2, 3}}
	mustSinglePeer(t, pair[0].dev).SendP2PControl(want.Encode())
	select {
	case event := <-client.controlQueue:
		if event.message == nil || event.message.Subtype != want.Subtype || event.message.TargetID != want.TargetID {
			t.Fatalf("P2P control message = %+v, want subtype %d target %d", event.message, want.Subtype, want.TargetID)
		}
		if len(event.message.Payload) != len(want.Payload) {
			t.Fatalf("P2P payload length = %d, want %d", len(event.message.Payload), len(want.Payload))
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timeout waiting for authenticated P2P control payload")
	}
}

func TestBoundedCandidatesAcrossAuthenticatedP2PControl(t *testing.T) {
	pair := genTestPair(t, false)
	client := NewP2PClient(pair[1].dev, mustSinglePeer(t, pair[1].dev).handshake.remoteStatic)
	pair[1].dev.p2pClient.Store(client)
	pair.Send(t, Ping, nil)

	ifaces := make([]p2pLocalInterface, 0, 102)
	for i := 0; i < 100; i++ {
		ifaces = append(ifaces, p2pLocalInterface{
			name: fmt.Sprintf("veth%d", i), flags: net.FlagUp,
			ips: []net.IP{net.IPv4(172, 20, byte(i), 2)},
		})
	}
	ifaces = append(ifaces, p2pLocalInterface{name: "eth0", flags: net.FlagUp,
		ips: []net.IP{net.ParseIP("10.0.0.2"), net.ParseIP("2001:db8::20")}})
	candidates := filterLocalCandidates(net.ParseIP("10.0.0.2"), nil, ifaces, "wantastic0", 51820)
	for _, tc := range []struct {
		subtype uint8
		prefix  []byte
	}{
		{P2PSubtypeRegister, nil},
		{P2PSubtypePunchRelay, []byte{10, 0, 0, 2}},
	} {
		msg := &P2PMessage{Subtype: tc.subtype,
			Payload: AppendP2PCandidatePayload(tc.prefix, candidates)}
		if len(msg.Encode()) > 500 {
			t.Fatalf("subtype %d control message exceeds size budget", tc.subtype)
		}
		mustSinglePeer(t, pair[0].dev).SendP2PControl(msg.Encode())
		select {
		case event := <-client.controlQueue:
			if event.message == nil || event.message.Subtype != tc.subtype {
				t.Fatalf("authenticated subtype = %+v, want %d", event.message, tc.subtype)
			}
			got := DecodeP2PCandidatePayload(event.message.Payload, len(tc.prefix))
			if len(got) != len(candidates) || got[0].String() != candidates[0].String() {
				t.Fatalf("authenticated candidates = %v, want %v", got, candidates)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("timeout receiving encrypted subtype %d", tc.subtype)
		}
	}
}
