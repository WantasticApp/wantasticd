package embedcore

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"wantastic-agent/internal/auth"
	"wantastic-agent/internal/platform/sockprotect"
)

// TestCoreOpsCoverContract checks the core's own ops of
// docs/embed-core-contract.md §9 and that only network.changed needs a
// running core.
func TestCoreOpsCoverContract(t *testing.T) {
	for _, op := range []string{"network.changed", "power.changed", "version", "claim.wait", "config.from_claim", "diagnostics"} {
		if _, ok := coreOps[op]; !ok {
			t.Errorf("op %s is missing", op)
		}
		if _, ok := ops[op]; ok {
			t.Errorf("op %s is also a local API op", op)
		}
	}
	stop()
	if r := call(t, `{"op":"version"}`); r["ok"] != true || r["go"] != runtime.Version() || r["os"] != runtime.GOOS || r["version"] == "" {
		t.Fatalf("version while stopped = %v", r)
	}
	if r := call(t, `{"op":"config.from_claim"}`); r["ok"] != false || r["error"] != "claim is required" {
		t.Fatalf("config.from_claim without a claim = %v", r)
	}
	if r := call(t, `{"op":"claim.wait","server":"https://console.example"}`); r["ok"] != false || !strings.Contains(r["error"].(string), "required") {
		t.Fatalf("claim.wait without a key = %v", r)
	}
	if r := call(t, `{"op":"power.changed","screen_on":"yes"}`); r["ok"] != false || !strings.Contains(r["error"].(string), "screen_on") {
		t.Fatalf("power.changed with a bad field = %v", r)
	}
}

// TestNetworkChangedKeepsNetworkWhileStopped checks that net_handle and
// dns_servers are kept with no core running (a claim before wt_start
// resolves on the right network) and that a field left out keeps its value.
func TestNetworkChangedKeepsNetworkWhileStopped(t *testing.T) {
	stop()
	t.Cleanup(func() { sockprotect.SetNetwork(0); sockprotect.SetDNSServers(nil) })
	r := call(t, `{"op":"network.changed","reason":"available","net_handle":432902426637,"transport":"wifi","dns_servers":["192.0.2.1","2001:db8::1"],"has_ipv6":true}`)
	if r["ok"] != false || r["error"] != "the core is not running" {
		t.Fatalf("network.changed while stopped = %v", r)
	}
	if sockprotect.Network() != 432902426637 || len(sockprotect.DNSServers()) != 2 {
		t.Fatalf("network %d, DNS %v", sockprotect.Network(), sockprotect.DNSServers())
	}
	call(t, `{"op":"network.changed","transport":"cellular"}`)
	if sockprotect.Network() != 432902426637 || len(sockprotect.DNSServers()) != 2 {
		t.Fatal("fields left out were reset")
	}
	call(t, `{"op":"network.changed","net_handle":0,"dns_servers":[]}`)
	if sockprotect.Network() != 0 || sockprotect.DNSServers() != nil {
		t.Fatal("fields sent empty were kept")
	}
}

// TestPowerChangedWakeEpoch checks that a wake from more than a minute of
// Doze starts a network epoch, and that a short Doze, a screen that was only
// off, a wake right after a network.changed and a second wake within a few
// minutes do not.
func TestPowerChangedWakeEpoch(t *testing.T) {
	clock := time.Unix(1_800_000_000, 0)
	epochs := 0
	oldNow, oldEpoch := powerNow, powerEpoch
	powerNow = func() time.Time { return clock }
	powerEpoch = func() error { epochs++; return nil }
	t.Cleanup(func() {
		powerNow, powerEpoch = oldNow, oldEpoch
		power = &powerState{screenOn: true}
	})
	// The epoch needs a session; a stopped core only records the state.
	core.mu.Lock()
	core.sess = &session{}
	core.mu.Unlock()
	t.Cleanup(func() { core.mu.Lock(); core.sess = nil; core.mu.Unlock() })

	step := func(req string, d time.Duration, wantEpoch bool) map[string]any {
		t.Helper()
		clock = clock.Add(d)
		before := epochs
		r := call(t, req)
		if r["ok"] != true || (epochs > before) != wantEpoch || (r["epoch"] == true) != wantEpoch {
			t.Fatalf("%s after %v = %v (epochs %d -> %d)", req, d, r, before, epochs)
		}
		return r
	}
	// Screen off for ten minutes: keepalives ran, no epoch.
	if r := step(`{"op":"power.changed","screen_on":false}`, 0, false); r["asleep"] != false {
		t.Fatalf("screen off alone is asleep: %v", r)
	}
	step(`{"op":"power.changed","screen_on":true}`, 10*time.Minute, false)
	// A short Doze.
	step(`{"op":"power.changed","screen_on":false}`, time.Second, false)
	if r := step(`{"op":"power.changed","idle":true}`, time.Second, false); r["asleep"] != true {
		t.Fatalf("Doze is not asleep: %v", r)
	}
	step(`{"op":"power.changed","idle":false}`, 30*time.Second, false)
	// A long Doze: the wake starts an epoch, whatever the screen does.
	step(`{"op":"power.changed","idle":true}`, time.Second, false)
	step(`{"op":"power.changed","screen_on":true}`, time.Minute, false) // still idle
	if r := step(`{"op":"power.changed","idle":false,"power_save":true}`, time.Minute, true); r["asleep"] != false || r["power_save"] != true {
		t.Fatalf("wake = %v", r)
	}
	// Another long Doze within wakeEpochEvery: no second epoch.
	step(`{"op":"power.changed","idle":true}`, time.Second, false)
	step(`{"op":"power.changed","idle":false}`, 2*time.Minute, false)
	// A long Doze whose wake follows a network.changed (already an epoch;
	// with no agent it moves nothing): no second epoch.
	step(`{"op":"power.changed","idle":true}`, time.Second, false)
	clock = clock.Add(10 * time.Minute)
	call(t, `{"op":"network.changed","reason":"wake"}`)
	step(`{"op":"power.changed","idle":false}`, time.Second, false)
	// The same wake without it starts one.
	step(`{"op":"power.changed","idle":true}`, time.Second, false)
	step(`{"op":"power.changed","idle":false}`, 10*time.Minute, true)
}

// TestClaimOps runs claim.wait against a console stand-in whose claim
// websocket is unavailable (the signed claim-config request answers), then
// config.from_claim on the claim it returned.
func TestClaimOps(t *testing.T) {
	stop()
	t.Setenv("WANTASTIC_STATE_DIR", "")
	t.Setenv("WANTASTIC_CONFIG_DIR", "")
	priv, pub := newKey(t)
	_, hubPub := newKey(t)
	pubB64 := base64.StdEncoding.EncodeToString(pub[:])
	var mu sync.Mutex
	claimed := false
	console := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != auth.ClaimConfigPath {
			http.NotFound(w, r) // the claim-wait websocket
			return
		}
		if r.URL.Query().Get("public_key") != pubB64 || r.Header.Get(auth.HeaderSig) == "" || r.Header.Get(auth.HeaderDevice) == "" {
			http.Error(w, "unsigned", http.StatusUnauthorized)
			return
		}
		mu.Lock()
		defer mu.Unlock()
		json.NewEncoder(w).Encode(auth.ClaimConfig{
			Claimed:    claimed,
			PublicKey:  pubB64,
			AssignedIP: "10.6.85.98/32",
			ServerKey:  base64.StdEncoding.EncodeToString(hubPub[:]),
			Endpoint:   "203.0.113.7:51821",
			AllowedIPs: []string{"10.6.85.96/27"},
			DNSServers: []string{"10.6.85.97"},
		})
	}))
	defer console.Close()

	stateDir := t.TempDir()
	wait := `{"op":"claim.wait","server":"` + console.URL + `","public_key":"` + pubB64 + `","timeout_s":1,"state_dir":"` + stateDir + `"}`
	if r := call(t, wait); r["ok"] != true || r["claimed"] != false {
		t.Fatalf("claim.wait before the claim = %v", r)
	}
	mu.Lock()
	claimed = true
	mu.Unlock()
	r := call(t, wait)
	if r["ok"] != true || r["claimed"] != true {
		t.Fatalf("claim.wait after the claim = %v", r)
	}
	claim, _ := json.Marshal(r["claim"])

	// The claim as an object and as a JSON string give the same config.
	req := func(c string) string {
		return `{"op":"config.from_claim","server":"` + console.URL + `","private_key":"` + base64.StdEncoding.EncodeToString(priv[:]) +
			`","public_key":"` + pubB64 + `","claim":` + c + `}`
	}
	quoted, _ := json.Marshal(string(claim))
	for _, c := range []string{string(claim), string(quoted)} {
		cr := call(t, req(c))
		cfg, _ := cr["config"].(map[string]any)
		server, _ := cfg["server"].(map[string]any)
		iface, _ := cfg["interface"].(map[string]any)
		if cr["ok"] != true || server["endpoint"] != "203.0.113.7" || server["port"] != float64(51821) ||
			!slices.Equal(strs(iface["addresses"]), []string{"10.6.85.98/32"}) {
			t.Fatalf("config.from_claim = %v", cr)
		}
	}
	if cr := call(t, req(`{"claimed":false}`)); cr["ok"] != false {
		t.Fatalf("config.from_claim on an unclaimed device = %v", cr)
	}
}

// TestEmbeddedProtectsSockets checks that with a protect hook every
// WireGuard socket is handed to it before it binds, the reopened ones after
// network.changed included, and that the tunnel works on them.
func TestEmbeddedProtectsSockets(t *testing.T) {
	requireEmbeddedPlatform(t)
	var mu sync.Mutex
	udp := 0
	SetProtect(func(fd int) error {
		if typ, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_TYPE); err == nil && typ == unix.SOCK_DGRAM {
			mu.Lock()
			udp++
			mu.Unlock()
		}
		return nil
	})
	defer SetProtect(nil)
	count := func() int { mu.Lock(); defer mu.Unlock(); return udp }

	clientPriv, clientPub := newKey(t)
	hubPub, hubPort, _ := startHub(t, clientPub)
	tunFD, _ := socketpair(t)
	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "embedcore-protect-test",
		"private_key": base64.StdEncoding.EncodeToString(clientPriv[:]),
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
	started := count()
	if started == 0 {
		t.Fatal("no UDP socket went through the protect hook")
	}
	// Let the first handshake finish: one whose response reaches a socket
	// network.changed just closed is retried only after WireGuard's 5 s
	// rekey timeout, past this test's pings.
	for deadline := time.Now().Add(3 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		if hs, _ := call(t, `{"op":"status"}`)["hub_last_handshake"].(float64); hs != 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("no hub handshake before network.changed")
		}
	}
	if r := call(t, `{"op":"network.changed"}`); r["ok"] != true {
		t.Fatalf("network.changed = %v", r)
	}
	if count() <= started {
		t.Fatalf("the reopened sockets were not protected (%d before, %d after)", started, count())
	}
	pr := call(t, `{"op":"ping","ip":"10.99.0.1","count":3,"interval_ms":100,"timeout_ms":1000}`)
	if res, _ := pr["results"].([]any); pr["ok"] != true || len(res) != 1 || res[0].(map[string]any)["received"].(float64) < 1 {
		t.Fatalf("ping the hub on protected sockets = %v", pr)
	}
}
