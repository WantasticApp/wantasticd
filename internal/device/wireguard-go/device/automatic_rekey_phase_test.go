package device

import (
	"encoding/hex"
	"fmt"
	"os"
	"strconv"
	"testing"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
)

// TestAutomaticRekeyPhaseCohort uses complete WireGuard devices as clients. No
// test code sends a handshake or a keepalive; each client's normal 25-second
// persistent-keepalive and 120-second rekey timers drive the exchange.
// It is an opt-in long test because a protocol-timed rekey takes minutes.
func TestAutomaticRekeyPhaseCohort(t *testing.T) {
	count, err := strconv.Atoi(os.Getenv("WG_AUTO_REKEY_PHASE_COUNT"))
	if err != nil || count < 1 {
		t.Skip("set WG_AUTO_REKEY_PHASE_COUNT to an explicit positive count")
	}
	if count > 250 {
		t.Fatal("cohort test is limited to 250 full client devices")
	}
	hubTUN := tuntest.NewChannelTUN()
	<-hubTUN.TUN().Events()
	hub := NewDevice(hubTUN.TUN(), conn.NewDefaultBind(), NewLogger(LogLevelSilent, "auto-rekey-hub: "))
	t.Cleanup(hub.Close)
	hubKey, err := newPrivateKey()
	if err != nil {
		t.Fatal(err)
	}
	if err := hub.SetPrivateKey(hubKey); err != nil {
		t.Fatal(err)
	}
	keys := make([]NoisePrivateKey, count)
	hubPeers := make([]*Peer, count)
	for i := range keys {
		keys[i], err = newPrivateKey()
		if err != nil {
			t.Fatal(err)
		}
		hubPeers[i], err = hub.NewPeer(keys[i].publicKey())
		if err != nil {
			t.Fatal(err)
		}
	}
	if err := hub.Up(); err != nil {
		t.Fatal(err)
	}
	hubPublic := hubKey.publicKey()
	started := time.Now()
	for i, key := range keys {
		clientTUN := tuntest.NewChannelTUN()
		<-clientTUN.TUN().Events()
		client := NewDevice(clientTUN.TUN(), conn.NewDefaultBind(), NewLogger(LogLevelSilent, fmt.Sprintf("auto-rekey-client-%d: ", i)))
		t.Cleanup(client.Close)
		cfg := uapiCfg("private_key", hex.EncodeToString(key[:]), "listen_port", "0",
			"public_key", hex.EncodeToString(hubPublic[:]),
			"endpoint", fmt.Sprintf("127.0.0.1:%d", hub.net.port),
			"persistent_keepalive_interval", "25")
		if err := client.IpcSet(cfg); err != nil {
			t.Fatalf("client %d config: %v", i, err)
		}
		if err := client.Up(); err != nil {
			t.Fatalf("client %d up: %v", i, err)
		}
	}
	t.Logf("clients=%d configured_in=%s", count, time.Since(started))
	initialAt := time.Time{}
	deadline := started.Add(200 * time.Second)
	for time.Now().Before(deadline) {
		initial, rekeyed, online := 0, 0, 0
		for _, peer := range hubPeers {
			if peer.handshakeCount.Load() >= 1 {
				initial++
			}
			if peer.handshakeCount.Load() >= 2 {
				rekeyed++
			}
			if last := peer.lastHandshakeNano.Load(); last > 0 && time.Since(time.Unix(0, last)) < 75*time.Second && peer.keypairs.Current() != nil {
				online++
			}
		}
		if initial == count && initialAt.IsZero() {
			initialAt = time.Now()
			t.Logf("automatic_initial_handshakes=%d elapsed=%s", initial, time.Since(started))
		}
		if rekeyed == count {
			var earliest, latest int64
			for _, peer := range hubPeers {
				at := peer.lastHandshakeNano.Load()
				if earliest == 0 || at < earliest {
					earliest = at
				}
				if at > latest {
					latest = at
				}
			}
			t.Logf("automatic_rekeys=%d online=%d elapsed=%s since_initial=%s", rekeyed, online,
				time.Since(started), time.Since(initialAt))
			t.Logf("automatic_rekey_spread=%s", time.Duration(latest-earliest))
			if count >= 50 && time.Duration(latest-earliest) < 15*time.Second {
				t.Fatalf("automatic rekeys remained synchronized: spread=%s", time.Duration(latest-earliest))
			}
			if online != count {
				t.Fatalf("only %d of %d peers online after automatic rekey", online, count)
			}
			return
		}
		time.Sleep(500 * time.Millisecond)
	}
	pendingInitial, pendingRekeys := 0, 0
	for _, peer := range hubPeers {
		if peer.handshakeCount.Load() < 1 {
			pendingInitial++
		}
		if peer.handshakeCount.Load() < 2 {
			pendingRekeys++
		}
	}
	t.Fatalf("timed out waiting for client timers: pending_initial=%d pending_rekeys=%d", pendingInitial, pendingRekeys)
}
