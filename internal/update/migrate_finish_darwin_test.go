//go:build darwin

package update

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// T7: migrate-finish.sh in a temp root with fake launchctl and pkgutil on
// PATH. It must remove the daemon and the tray, keep the state directory,
// mark the state done, and be safe to run again.
func TestMigrateFinishScript(t *testing.T) {
	root := t.TempDir()
	fakes := t.TempDir()
	calls := filepath.Join(t.TempDir(), "calls")
	for _, tool := range []string{"launchctl", "pkgutil"} {
		script := "#!/bin/sh\necho \"" + tool + " $*\" >> '" + calls + "'\nexit 0\n"
		if err := os.WriteFile(filepath.Join(fakes, tool), []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	mk := func(rel, body string) string {
		p := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	stateDir := filepath.Join(root, "Library", "Application Support", "Wantastic")
	daemonPlist := mk("Library/LaunchDaemons/com.wantastic.wantasticd.plist", "x")
	trayPlist := mk("Library/LaunchAgents/com.wantastic.tray.plist", "x")
	bin := mk("usr/local/bin/wantasticd", "x")
	prev := mk("usr/local/bin/wantasticd.previous", "x")
	port := mk("tmp/wantasticd_ipc_port", "9034")
	config := mk("Library/Application Support/Wantastic/config.conf", "[Interface]\n")
	accounts := mk("Library/Application Support/Wantastic/accounts/index.json", "{}")
	deviceID := mk("Library/Application Support/Wantastic/.device-id", "abc\n")
	noTray := mk("Library/Application Support/Wantastic/no-tray", "")
	token := mk("Library/Application Support/Wantastic/migration/token", "t")
	download := mk("Library/Application Support/Wantastic/migration/download/Wantastic.zip", "z")
	logFile := mk("Library/Logs/Wantastic/wantasticd.log", "log")

	var s MigrationState
	s.To(PhaseCommitted, t0)
	if err := SaveMigrationState(StatePath(stateDir), s); err != nil {
		t.Fatal(err)
	}
	script := filepath.Join(t.TempDir(), "migrate-finish.sh")
	if err := os.WriteFile(script, migrateFinishScript, 0o700); err != nil {
		t.Fatal(err)
	}
	run := func() (string, error) {
		cmd := exec.Command("/bin/sh", script, stateDir)
		cmd.Env = append(os.Environ(), "WT_ROOT="+root, "PATH="+fakes+":/usr/bin:/bin:/usr/sbin:/sbin")
		out, err := cmd.CombinedOutput()
		return string(out), err
	}
	for i := 0; i < 2; i++ {
		out, err := run()
		if err != nil {
			t.Fatalf("run %d: %v\n%s", i, err, out)
		}
	}
	for _, gone := range []string{daemonPlist, trayPlist, bin, prev, port, noTray, token, filepath.Dir(download)} {
		if _, err := os.Stat(gone); !os.IsNotExist(err) {
			t.Errorf("%s not removed", gone)
		}
	}
	for _, kept := range []string{config, accounts, deviceID, logFile} {
		if _, err := os.Stat(kept); err != nil {
			t.Errorf("%s removed: %v", kept, err)
		}
	}
	got, err := LoadMigrationState(StatePath(stateDir))
	if err != nil || got.State != PhaseDone || !got.Since.Equal(t0) {
		t.Fatalf("state %+v %v", got, err)
	}
	if fi, _ := os.Stat(StatePath(stateDir)); fi.Mode().Perm() != 0o644 {
		t.Fatalf("state mode %v", fi.Mode())
	}
	b, _ := os.ReadFile(calls)
	log := string(b)
	for _, want := range []string{"launchctl bootout system/com.wantastic.wantasticd", "pkgutil --forget app.wantastic.wantasticd"} {
		if !strings.Contains(log, want) {
			t.Errorf("not called: %s\n%s", want, log)
		}
	}
	// The daemon plist goes before the bootout (nothing reloads it).
	if strings.Contains(log, "launchctl load") || strings.Contains(log, "bootstrap") {
		t.Fatalf("finish loaded something: %s", log)
	}
}

func TestMigrateFinishScriptRefusesWithoutCommit(t *testing.T) {
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	daemon := filepath.Join(root, "Library", "LaunchDaemons", "com.wantastic.wantasticd.plist")
	os.MkdirAll(filepath.Dir(daemon), 0o755)
	os.WriteFile(daemon, []byte("x"), 0o644)
	var s MigrationState
	s.To(PhaseReleased, t0)
	if err := SaveMigrationState(StatePath(stateDir), s); err != nil {
		t.Fatal(err)
	}
	script := filepath.Join(t.TempDir(), "f.sh")
	os.WriteFile(script, migrateFinishScript, 0o700)
	cmd := exec.Command("/bin/sh", script, stateDir)
	cmd.Env = append(os.Environ(), "WT_ROOT="+root, "PATH=/nonexistent:/usr/bin:/bin")
	if err := cmd.Run(); err == nil {
		t.Fatal("finish ran without a commit")
	}
	if _, err := os.Stat(daemon); err != nil {
		t.Fatal("daemon removed without a commit")
	}
}
