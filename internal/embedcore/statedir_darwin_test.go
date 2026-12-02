//go:build darwin

package embedcore

import (
	"encoding/base64"
	"encoding/json"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TestEmbeddedWritesOnlyStateDir checks docs/embed-core-contract.md §4 "no
// files outside the state directory": with HOME, TMPDIR and the working directory
// pointing at empty directories, a session (start, the ops, WUSP warmup,
// stop) leaves all three empty. Daemon fallbacks such as the IPC port file
// in os.TempDir, the WUSP transfer directory, exitnode.json beside an
// unknown config and os.UserConfigDir would land there.
func TestEmbeddedWritesOnlyStateDir(t *testing.T) {
	clientPriv, clientPub := newKey(t)
	hubPub, hubPort, _ := startHub(t, clientPub)
	tunFD, _ := socketpair(t)
	stateDir := newStateDir(t)
	// Every fixture that allocates under os.TempDir is made above this
	// line; nothing below may.
	home, tmp, cwd := t.TempDir(), t.TempDir(), t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("TMPDIR", tmp)
	t.Chdir(cwd)

	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "embedcore-statedir-test",
		"private_key": base64.StdEncoding.EncodeToString(clientPriv[:]),
		"server": map[string]any{
			"endpoint":             "127.0.0.1",
			"port":                 hubPort,
			"public_key":           base64.StdEncoding.EncodeToString(hubPub[:]),
			"allowed_ips":          []string{"10.99.0.0/24"},
			"persistent_keepalive": 1,
		},
		"interface":            map[string]any{"addresses": []string{"10.99.0.2/32"}, "mtu": 1380, "dns": []string{"10.99.0.1"}},
		"disable_port_mapping": true,
	})
	if err := start(string(cfg), tunFD, stateDir); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer stop()

	for _, req := range []string{
		`{"op":"status"}`,
		`{"op":"exitnode.status"}`,
		`{"op":"accounts"}`,
		`{"op":"ping","ip":"10.99.0.1","count":1,"timeout_ms":500}`,
		`{"op":"exitnode.offer","enabled":true}`,
		`{"op":"exitnode.offer","enabled":false}`,
		`{"op":"localaccess","enabled":true}`,
		`{"op":"localaccess","enabled":false}`,
		`{"op":"network.changed"}`,
		`{"op":"disconnect"}`,
		`{"op":"connect"}`,
	} {
		call(t, req)
	}
	// WUSP initialises and warms its data model within a few seconds.
	time.Sleep(5 * time.Second)
	stop()

	for name, dir := range map[string]string{"HOME": home, "TMPDIR": tmp, "working directory": cwd} {
		var found []string
		_ = filepath.WalkDir(dir, func(path string, _ fs.DirEntry, err error) error {
			if err == nil && path != dir {
				rel, _ := filepath.Rel(dir, path)
				found = append(found, rel)
			}
			return nil
		})
		if len(found) > 0 {
			t.Errorf("the embedded core wrote outside its state directory, in %s:\n  %s", name, strings.Join(found, "\n  "))
		}
	}
	if _, err := os.Stat(filepath.Join(stateDir, configFileName)); err != nil {
		t.Errorf("configuration not in the state directory: %v", err)
	}
}
