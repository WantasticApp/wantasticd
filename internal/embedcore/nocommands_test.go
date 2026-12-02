//go:build darwin

package embedcore

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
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

// TestEmbeddedRunsNoCommands starts the core with PATH pointing at shims
// that record every call, lets the tunnel, WUSP warmup and the read-only
// ops run, and fails if any shim was called or the process forked at all
// (tools run by absolute path, such as /sbin/route, never reach a shim).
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
	hubPub, hubPort, _ := startHub(t, clientPub)
	tunFD, _ := socketpair(t)
	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "embedcore-nocmd-test",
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
	// Watched from here: the hub stand-in above is a daemon-mode WireGuard
	// device, whose bind runs netstat.
	forks := watchForks(t)
	if err := start(string(cfg), tunFD, newStateDir(t)); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer stop()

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
