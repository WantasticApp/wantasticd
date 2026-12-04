package embedcore

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// TestEmbeddedOpsAndAccounts starts the core against a local hub and checks
// that every op reaches a handler of the agent's local API (no fork of the
// handlers), that status carries the daemon's peer list, and the account ops
// the main engine test does not call: accounts.add and accounts.remove.
func TestEmbeddedOpsAndAccounts(t *testing.T) {
	requireEmbeddedPlatform(t)
	clientPriv, clientPub := newKey(t)
	hubPub, hubPort, _ := startHub(t, clientPub)
	tunFD, _ := socketpair(t)
	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "embedcore-ops-test",
		"private_key": base64.StdEncoding.EncodeToString(clientPriv[:]),
		"server": map[string]any{
			"endpoint":    "127.0.0.1",
			"port":        hubPort,
			"public_key":  base64.StdEncoding.EncodeToString(hubPub[:]),
			"allowed_ips": []string{"10.99.0.0/24"},
		},
		"interface":            map[string]any{"addresses": []string{"10.99.0.2/32"}, "mtu": 1380},
		"disable_port_mapping": true,
	})
	stateDir := newStateDir(t)
	if err := start(string(cfg), tunFD, stateDir); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer stop()

	// The configuration and the log live in the state directory.
	for _, name := range []string{configFileName, logFileName} {
		if _, err := os.Stat(filepath.Join(stateDir, name)); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}

	// PATCH: every handler refuses it (405, or 403 from the control
	// guard) without acting; only a path the API lacks answers 404.
	agt := running()
	if code, _ := serve(agt, http.MethodPatch, "/api/not-an-endpoint", nil); code != http.StatusNotFound {
		t.Fatalf("an unknown path answers %d", code)
	}
	for op, spec := range ops {
		if code, body := serve(agt, http.MethodPatch, spec.path, nil); code == http.StatusNotFound {
			t.Errorf("op %s: %s is not a local API endpoint: %s", op, spec.path, body)
		}
	}

	// Status is the daemon's StatusResponse, peers included (the hub here).
	st := call(t, `{"op":"status"}`)
	peers, _ := st["peers"].([]any)
	if st["ok"] != true || len(peers) == 0 {
		t.Fatalf("status = %v", st)
	}
	for _, field := range []string{"public_key", "endpoint", "is_p2p", "p2p_state", "last_handshake"} {
		if _, ok := peers[0].(map[string]any)[field]; !ok {
			t.Errorf("status peer lacks %s: %v", field, peers[0])
		}
	}

	// accounts.add stores a pending account with its claim link; the hub
	// address is unreachable, so it stays pending.
	add := call(t, `{"op":"accounts.add","name":"Second","server":"http://127.0.0.1:1"}`)
	added, _ := add["added"].(map[string]any)
	if add["ok"] != true || added == nil || added["pending"] != true || added["claim_url"] == "" || added["name"] != "Second" {
		t.Fatalf("accounts.add = %v", add)
	}
	if list := call(t, `{"op":"accounts"}`)["accounts"].([]any); len(list) != 2 {
		t.Fatalf("accounts after add = %v", list)
	}
	id := added["id"].(string)

	// The active account cannot be removed; the pending one can, once.
	active := activeAccount(t)
	if r := call(t, fmt.Sprintf(`{"op":"accounts.remove","id":%q}`, active)); r["ok"] != false {
		t.Fatalf("removing the active account = %v", r)
	}
	if r := call(t, fmt.Sprintf(`{"op":"accounts.remove","id":%q}`, id)); r["ok"] != true || len(r["accounts"].([]any)) != 1 {
		t.Fatalf("accounts.remove = %v", r)
	}
	if r := call(t, fmt.Sprintf(`{"op":"accounts.remove","id":%q}`, id)); r["ok"] != false || r["error"] == "" {
		t.Fatalf("removing it again = %v", r)
	}
	if r := call(t, `{"op":"status"}`); r["ok"] != true || running() != agt {
		t.Fatalf("the account ops disturbed the agent: %v", r)
	}

	// Ping with no target (the gateway) and a bad argument type.
	if r := call(t, `{"op":"ping","count":[1]}`); r["ok"] != false || r["error"] == "" {
		t.Fatalf("ping with an array count = %v", r)
	}
	if r := call(t, `{"op":"ping","count":1,"timeout_ms":500}`); r["ok"] == nil {
		t.Fatalf("ping without a target = %v", r)
	}

	stop()
	deadline := time.Now().Add(5 * time.Second)
	for core.session() != nil && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if core.session() != nil || running() != nil {
		t.Fatal("the core still runs after stop")
	}
}

// newStateDir is t.TempDir for a core state directory. WUSP goroutines may
// still write their cache into it for a moment after stop, which makes the
// RemoveAll of t.TempDir fail; the removal here retries and logs that.
func newStateDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "embedcore-state-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		for i := 0; ; i++ {
			err := os.RemoveAll(dir)
			if err == nil {
				return
			}
			if i == 0 {
				t.Logf("state directory still written to after stop: %v", err)
			}
			if i == 50 {
				t.Errorf("state directory: %v", err)
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
	})
	return dir
}
