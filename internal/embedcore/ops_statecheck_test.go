package embedcore

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestStateCheck(t *testing.T) {
	dir := t.TempDir()
	r := call(t, `{"op":"state.check","state_dir":"`+dir+`"}`)
	if r["ok"] != true || r["signed_in"] != false || r["device_id"] != false {
		t.Fatalf("empty dir: %v", r)
	}
	if r := call(t, `{"op":"state.check"}`); r["ok"] == true {
		t.Fatalf("no state_dir: %v", r)
	}

	priv, pub := newKey(t)
	cfg, _ := json.Marshal(map[string]any{
		"private_key": base64.StdEncoding.EncodeToString(priv[:]),
		"server":      map[string]any{"endpoint": "192.0.2.1", "public_key": base64.StdEncoding.EncodeToString(pub[:])},
		"interface":   map[string]any{"addresses": []string{"10.0.0.5/32"}},
	})
	os.WriteFile(filepath.Join(dir, "config.conf"), cfg, 0o600)
	os.WriteFile(filepath.Join(dir, ".device-id"), []byte("abc\n"), 0o600)
	before, _ := os.ReadDir(dir)
	r = call(t, `{"op":"state.check","state_dir":"`+dir+`"}`)
	if r["ok"] != true || r["signed_in"] != true || r["device_id"] != true || r["accounts"] != float64(1) ||
		r["public_key"] != base64.StdEncoding.EncodeToString(pub[:]) {
		t.Fatalf("signed in: %v", r)
	}
	// Read-only: nothing was created (no accounts index, no device id).
	after, _ := os.ReadDir(dir)
	if len(after) != len(before) {
		t.Fatalf("state.check wrote files: %v -> %v", before, after)
	}

	os.MkdirAll(filepath.Join(dir, "accounts"), 0o700)
	os.WriteFile(filepath.Join(dir, "accounts", "index.json"), []byte(`{"accounts":[{"id":"aa"},{"id":"bb","pending":true}]}`), 0o600)
	os.WriteFile(filepath.Join(dir, "accounts", "aa.conf"), cfg, 0o600)
	os.WriteFile(filepath.Join(dir, "accounts", "bb.key"), []byte(`{"id":"bb"}`), 0o600)
	if r := call(t, `{"op":"state.check","state_dir":"`+dir+`"}`); r["ok"] != true || r["accounts"] != float64(2) {
		t.Fatalf("accounts: %v", r)
	}
	os.WriteFile(filepath.Join(dir, "accounts", "aa.conf"), []byte(`{"private_key":""}`), 0o600)
	if r := call(t, `{"op":"state.check","state_dir":"`+dir+`"}`); r["ok"] == true {
		t.Fatalf("broken account accepted: %v", r)
	}
	os.WriteFile(filepath.Join(dir, "config.conf"), []byte("{broken"), 0o600)
	if r := call(t, `{"op":"state.check","state_dir":"`+dir+`"}`); r["ok"] == true {
		t.Fatalf("broken config accepted: %v", r)
	}
}
