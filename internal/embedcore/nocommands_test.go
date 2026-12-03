//go:build darwin

package embedcore

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"wantastic-agent/internal/auth"
)

// commandShims are the tools the daemon runs by name on macOS: route, DNS,
// firewall and interface setup, the updater and launchd, and the WUSP host
// collectors. None may run inside the app extension
// (docs/embed-core-contract.md §4: "no subprocesses").
var commandShims = []string{
	"route", "ifconfig", "networksetup", "scutil", "pfctl", "sysctl", "launchctl",
	"socketfilterfw", "dscacheutil", "killall", "osascript", "open", "installer",
	"sw_vers", "uname", "hostname", "ioreg", "system_profiler", "systemsetup",
	"netstat", "vm_stat", "arp", "ndp", "ping", "ping6", "sh", "bash", "zsh",
}

// TestEmbeddedRunsNoCommands claims the device (claim.wait and
// config.from_claim, as the app does before any wt_start) and starts the
// core on the configuration that gives, with PATH pointing at shims that
// record every call; it lets the tunnel, WUSP warmup and the read-only ops
// run, and fails if any shim was called or the process forked at all (tools
// run by absolute path, such as /sbin/route or ioreg's, never reach a
// shim). The claim and the running core must be the same device.
func TestEmbeddedRunsNoCommands(t *testing.T) {
	shims := t.TempDir()
	calls := filepath.Join(t.TempDir(), "calls")
	script := "#!/bin/sh\necho \"${0##*/} $*\" >> '" + calls + "'\nexit 1\n"
	shim := filepath.Join(t.TempDir(), "shim")
	if err := os.WriteFile(shim, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	// Every tool on the system PATH, so a command run by any name is
	// recorded instead of found missing.
	names := append([]string(nil), commandShims...)
	for _, dir := range filepath.SplitList(os.Getenv("PATH")) {
		entries, _ := os.ReadDir(dir)
		for _, e := range entries {
			names = append(names, e.Name())
		}
	}
	for _, name := range names {
		if err := os.Symlink(shim, filepath.Join(shims, name)); err != nil && !os.IsExist(err) {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", shims)

	clientPriv, clientPub := newKey(t)
	pubB64 := base64.StdEncoding.EncodeToString(clientPub[:])
	hubPub, hubPort, _ := startHub(t, clientPub)
	tunFD, _ := socketpair(t)
	stateDir := newStateDir(t)

	// The console stand-in: no claim websocket, an approved claim for the
	// hub stand-in on the signed claim-config request.
	var mu sync.Mutex
	var claimDevices []string
	console := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != auth.ClaimConfigPath {
			http.NotFound(w, r)
			return
		}
		mu.Lock()
		claimDevices = append(claimDevices, r.Header.Get(auth.HeaderDevice))
		mu.Unlock()
		json.NewEncoder(w).Encode(auth.ClaimConfig{
			Claimed:             true,
			PublicKey:           pubB64,
			AssignedIP:          "10.99.0.2/32",
			ServerKey:           base64.StdEncoding.EncodeToString(hubPub[:]),
			Endpoint:            "127.0.0.1:" + strconv.Itoa(hubPort),
			AllowedIPs:          []string{"10.99.0.0/24"},
			DNSServers:          []string{"10.99.0.1"},
			MTU:                 1380,
			PersistentKeepalive: 1,
		})
	}))
	defer console.Close()

	// Watched from here: the hub stand-in above is a daemon-mode WireGuard
	// device, whose bind runs netstat.
	forks := watchForks(t)
	wait := call(t, `{"op":"claim.wait","server":"`+console.URL+`","public_key":"`+pubB64+`","timeout_s":1,"state_dir":"`+stateDir+`"}`)
	if wait["ok"] != true || wait["claimed"] != true {
		t.Fatalf("claim.wait = %v", wait)
	}
	claim, _ := json.Marshal(wait["claim"])
	fromClaim := call(t, `{"op":"config.from_claim","server":"`+console.URL+`","private_key":"`+
		base64.StdEncoding.EncodeToString(clientPriv[:])+`","public_key":"`+pubB64+`","claim":`+string(claim)+`}`)
	cfgMap, _ := fromClaim["config"].(map[string]any)
	if fromClaim["ok"] != true || cfgMap == nil {
		t.Fatalf("config.from_claim = %v", fromClaim)
	}
	claimDeviceID, _ := cfgMap["device_id"].(string)
	cfgMap["disable_port_mapping"] = true
	cfg, _ := json.Marshal(cfgMap)
	if err := start(string(cfg), tunFD, stateDir); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer stop()

	// One device throughout: the claim requests, the configuration and the
	// running core all derive from the state directory's ID.
	hashed, err := auth.HashedDeviceID()
	if err != nil {
		t.Fatalf("device id of the running core: %v", err)
	}
	mu.Lock()
	for _, d := range claimDevices {
		if d != hashed {
			t.Errorf("claim.wait presented device %q, the running core is %q", d, hashed)
		}
	}
	if len(claimDevices) == 0 {
		t.Error("claim.wait made no signed claim request")
	}
	mu.Unlock()
	protected, err := auth.ProtectedDeviceID("wantastic")
	if err != nil {
		t.Fatal(err)
	}
	if sum := sha256.Sum256([]byte(protected)); claimDeviceID != hex.EncodeToString(sum[:]) {
		t.Errorf("config.from_claim device_id = %q, not the state directory's device", claimDeviceID)
	}
	if b, err := os.ReadFile(filepath.Join(stateDir, ".device-id")); err != nil || len(strings.TrimSpace(string(b))) == 0 {
		t.Errorf("no device ID in the state directory: %v", err)
	}

	for _, req := range []string{
		`{"op":"status"}`,
		`{"op":"exitnode.status"}`,
		`{"op":"accounts"}`,
		`{"op":"ping","ip":"10.99.0.1","count":1,"timeout_ms":500}`,
		`{"op":"disconnect"}`,
		`{"op":"connect"}`,
		`{"op":"network.changed"}`,
	} {
		if r := call(t, req); r["ok"] != true {
			t.Errorf("%s = %v", req, r)
		}
	}
	// Exit node and local access change routes and forwarding; they may be
	// refused here (no peer to offer to, no private LAN) but run nothing.
	for _, req := range []string{
		`{"op":"exitnode.offer","enabled":true}`,
		`{"op":"exitnode.offer","enabled":false}`,
		`{"op":"localaccess","enabled":true}`,
		`{"op":"localaccess","enabled":false}`,
	} {
		call(t, req)
	}
	// WUSP initialises and warms its data model within a few seconds.
	time.Sleep(5 * time.Second)
	stop()
	if msg := forks.stop(); msg != "" {
		t.Error(msg)
	}

	if b, err := os.ReadFile(calls); err == nil && len(b) > 0 {
		seen := map[string]bool{}
		var list []string
		for _, line := range strings.Split(strings.TrimSpace(string(b)), "\n") {
			if !seen[line] {
				seen[line] = true
				list = append(list, line)
			}
		}
		t.Errorf("the embedded core ran %d distinct commands:\n  %s", len(list), strings.Join(list, "\n  "))
	}
}
