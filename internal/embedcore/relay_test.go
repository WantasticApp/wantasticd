package embedcore

import (
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/netip"
	"strings"
	"testing"

	"wantastic-agent/internal/device/wireguard-go/conn"
	wgdevice "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/device/wireguard-go/tun/netstack"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
)

// startRelayHub runs a WireGuard hub that relays between its peers, as the
// Wantastic hub does for peers without a direct path: whatever it decrypts
// it routes again by allowed IPs (its TUN hands every written packet back
// as read).
func startRelayHub(t *testing.T, peers map[[32]byte]string) (pub [32]byte, port int) {
	t.Helper()
	priv, pub := newKey(t)
	ch := tuntest.NewChannelTUN()
	hub := wgdevice.NewDevice(ch.TUN(), conn.NewDefaultBind(), wgdevice.NewLogger(wgdevice.LogLevelSilent, "relay "))
	t.Cleanup(hub.Close)
	cfg := fmt.Sprintf("private_key=%s\nlisten_port=0\n", hex.EncodeToString(priv[:]))
	for key, ip := range peers {
		cfg += fmt.Sprintf("public_key=%s\nallowed_ip=%s/32\n", hex.EncodeToString(key[:]), ip)
	}
	if err := hub.IpcSet(cfg); err != nil {
		t.Fatal(err)
	}
	if err := hub.Up(); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	t.Cleanup(func() { close(done) })
	go func() {
		for {
			select {
			case p := <-ch.Inbound:
				select {
				case ch.Outbound <- p:
				case <-done:
					return
				}
			case <-done:
				return
			}
		}
	}()
	return pub, int(hub.ListenPort())
}

// startNetstackPeer runs another device of the network at ip on a userspace
// stack, which answers pings itself, connected to the hub only.
func startNetstackPeer(t *testing.T, priv [32]byte, ip string, hubPub [32]byte, hubPort int) {
	t.Helper()
	tdev, _, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr(ip)}, nil, 1380)
	if err != nil {
		t.Fatal(err)
	}
	dev := wgdevice.NewDevice(tdev, conn.NewDefaultBind(), wgdevice.NewLogger(wgdevice.LogLevelSilent, "peer "))
	t.Cleanup(dev.Close)
	cfg := fmt.Sprintf("private_key=%s\nlisten_port=0\npublic_key=%s\nendpoint=127.0.0.1:%d\nallowed_ip=10.99.0.0/24\npersistent_keepalive_interval=1\n",
		hex.EncodeToString(priv[:]), hex.EncodeToString(hubPub[:]), hubPort)
	if err := dev.IpcSet(cfg); err != nil {
		t.Fatal(err)
	}
	if err := dev.Up(); err != nil {
		t.Fatal(err)
	}
}

// TestEmbeddedPingThroughRelay is the field's "Ping all peers" from the
// macOS extension, on the relay: the echo the core injects goes to the hub,
// the hub relays it to the other device, and the reply comes back the same
// way and is taken off the TUN write path. The one-hop case (the echo
// answered by the WireGuard peer itself, as a direct peer answers) is
// TestEmbeddedEngine's ping of the hub. It also checks the diagnostics op
// of a running core.
func TestEmbeddedPingThroughRelay(t *testing.T) {
	requireEmbeddedPlatform(t)
	clientPriv, clientPub := newKey(t)
	peerPriv, peerPub := newKey(t)
	hubPub, hubPort := startRelayHub(t, map[[32]byte]string{clientPub: "10.99.0.2", peerPub: "10.99.0.3"})
	startNetstackPeer(t, peerPriv, "10.99.0.3", hubPub, hubPort)

	tunFD, _ := socketpair(t)
	privB64 := base64.StdEncoding.EncodeToString(clientPriv[:])
	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "embedcore-relay-test",
		"private_key": privB64,
		"server": map[string]any{
			"endpoint":             "127.0.0.1",
			"port":                 hubPort,
			"public_key":           base64.StdEncoding.EncodeToString(hubPub[:]),
			"allowed_ips":          []string{"10.99.0.0/24"},
			"persistent_keepalive": 1,
		},
		"interface":            map[string]any{"addresses": []string{"10.99.0.2/32"}, "mtu": 1380},
		"disable_port_mapping": true,
	})
	if err := start(string(cfg), tunFD, newStateDir(t)); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer stop()

	var pr map[string]any
	for range 3 { // the first echoes may wait on two handshakes
		pr = call(t, `{"op":"ping","ip":"10.99.0.3","count":4,"interval_ms":200,"timeout_ms":1500}`)
		if res, _ := pr["results"].([]any); pr["ok"] == true && len(res) == 1 && res[0].(map[string]any)["received"].(float64) >= 1 {
			break
		}
	}
	res, _ := pr["results"].([]any)
	if pr["ok"] != true || len(res) != 1 || res[0].(map[string]any)["received"].(float64) < 1 {
		t.Fatalf("ping 10.99.0.3 through the relay = %v", pr)
	}

	raw := request([]byte(`{"op":"diagnostics"}`))
	if strings.Contains(string(raw), privB64) || strings.Contains(string(raw), hex.EncodeToString(clientPriv[:])) {
		t.Fatal("the diagnostics carry the private key")
	}
	var d map[string]any
	if err := json.Unmarshal(raw, &d); err != nil {
		t.Fatal(err)
	}
	lines, _ := d["log"].([]any)
	joined := fmt.Sprint(lines...)
	if d["ok"] != true || d["running"] != true || d["status"] == nil || !strings.Contains(joined, "Core started") {
		t.Fatalf("diagnostics = ok %v running %v status %v, %d log lines", d["ok"], d["running"], d["status"] != nil, len(lines))
	}
	if pings, _ := d["pings"].(map[string]any); pings["sent"].(float64) < 1 || pings["replies"].(float64) < 1 {
		t.Fatalf("pings = %v", d["pings"])
	}
	call(t, `{"op":"network.changed","reason":"test"}`)
	d = call(t, `{"op":"diagnostics"}`)
	if nc, _ := d["network_changed"].(map[string]any); nc["count"].(float64) < 1 || nc["last_reason"] != "test" {
		t.Fatalf("network_changed = %v", d["network_changed"])
	}
}

// TestDiagnosticsWhileStopped: the log is there before wt_start (claims run
// then), and lines naming a private key are withheld.
func TestDiagnosticsWhileStopped(t *testing.T) {
	stop()
	// The ring is shared with every test before this one, whose logs carry
	// random hex keys: the secret must be a token no other line can hold.
	const secret = "diag-test-secret-7f3e"
	coreLog.Write([]byte("Diagnostics test line\n"))
	coreLog.Write([]byte("config private_key=" + secret + "\n"))
	d := call(t, `{"op":"diagnostics"}`)
	if d["ok"] != true || d["running"] != false || d["p2p"] != nil {
		t.Fatalf("diagnostics while stopped = %v", d)
	}
	lines := fmt.Sprint(d["log"].([]any)...)
	if !strings.Contains(lines, "Diagnostics test line") || strings.Contains(lines, secret) ||
		!strings.Contains(lines, "withheld from diagnostics") {
		t.Fatalf("log = %s", lines)
	}
	var r logRing
	for i := range diagLogLines + 10 {
		fmt.Fprintf(&r, "line %d\n", i)
	}
	got := r.snapshot()
	if len(got) != diagLogLines || got[0] != "line 10" || got[len(got)-1] != fmt.Sprintf("line %d", diagLogLines+9) {
		t.Fatalf("ring kept %d lines, first %q", len(got), got[0])
	}
}
