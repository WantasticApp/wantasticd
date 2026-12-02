//go:build p2pcompat_oldclient

package device

// New hub, old client, with the real old client code: this file is compiled
// only with the pre-Phase-2 client swapped in (-overlay replaces
// p2p_client.go with commit ba62b5e's and hides the Phase 2 files), so it
// checks what agents in the field do with what a Phase 2 hub sends. Run:
//
//	git show ba62b5e:internal/device/wireguard-go/device/p2p_client.go >$T/p2p_client.go
//	go test -tags p2pcompat_oldclient -overlay $T/overlay.json -run OldClient ./internal/device/wireguard-go/device
//
// with overlay.json mapping p2p_client.go to $T and p2p_phase2.go,
// p2p_phase2_wire.go, p2p_stun.go, p2p_classify.go, p2p_phase2_test.go and
// p2p_natlab_test.go to "".

import (
	"encoding/hex"
	"sync/atomic"
	"testing"
	"time"
)

func TestOldClientIgnoresPhase2HubMessages(t *testing.T) {
	client := NewP2PClient(&Device{log: NewLogger(LogLevelSilent, "")})
	defer client.Close()
	key := testPublicKey(0x61)
	client.peers[77] = &DiscoveredPeer{ID: 77, PublicKey: key, P2PCapable: true, State: P2PStateTrying, LastUsed: time.Unix(1000, 0)}
	client.attemptGates[77] = new(atomic.Int64)
	client.handleRegisterAck(registerAck(7, testUDP("198.51.100.9:51820")))
	epoch, observed := client.epoch, client.observedAddr
	for name, raw := range map[string]string{
		// What a Phase 2 hub sends (golden, from its encoder).
		"hubcaps": "01000001420300000000000000000000ffffcb0071320d9600000000000000000000ffffcb0071320d9700000000000000000000ffffcb0071320d98003c20010004000000",
		"decline": "010000004d01012c",
	} {
		payload, _ := hex.DecodeString(raw)
		subtype := uint8(10)
		if name == "decline" {
			subtype = 13
		}
		client.HandleMessage(&P2PMessage{Subtype: subtype, TargetID: 77, Payload: payload})
	}
	peer := client.peers[77]
	if client.myID != 7 || client.epoch != epoch || !equalUDPAddr(client.observedAddr, observed) ||
		peer.State != P2PStateTrying || peer.declines != 0 || client.attemptGates[77].Load() != 0 || len(client.sessions) != 0 {
		t.Fatalf("old client changed state: id=%d epoch=%d->%d peer=%+v", client.myID, epoch, client.epoch, peer)
	}
}
