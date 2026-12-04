package embedcore

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// The direct app's system extension runs this core on the daemon's own
// state directory, which after a migration holds migration/state.json with
// "done" (docs/macos-native-migration.md 1.4, F19). The daemon's tunnel
// guard must never apply here: the embedded core sets no migration, so it
// starts, disconnects and connects as usual with that file present.
func TestEmbeddedIgnoresMigrationState(t *testing.T) {
	requireEmbeddedPlatform(t)
	clientPriv, clientPub := newKey(t)
	hubPub, hubPort, _ := startHub(t, clientPub)
	tunFD, _ := socketpair(t)
	stateDir := newStateDir(t)
	if err := os.MkdirAll(filepath.Join(stateDir, "migration"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(stateDir, "migration", "state.json"), []byte(`{"state":"done","since":"2026-12-04T10:00:00Z"}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "embedcore-migrated",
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
	if err := start(string(cfg), tunFD, stateDir); err != nil {
		t.Fatalf("start with a migration state file: %v", err)
	}
	defer stop()
	if st := call(t, `{"op":"status"}`); st["device_running"] != true {
		t.Fatalf("status = %v", st)
	}
	if r := call(t, `{"op":"disconnect"}`); r["ok"] != true {
		t.Fatalf("disconnect = %v", r)
	}
	if r := call(t, `{"op":"connect"}`); r["ok"] != true || r["connected"] != true {
		t.Fatalf("connect with a migration state file = %v", r)
	}
	if st := call(t, `{"op":"status"}`); st["migration"] != nil {
		t.Fatalf("embedded status reports a migration: %v", st["migration"])
	}
}
