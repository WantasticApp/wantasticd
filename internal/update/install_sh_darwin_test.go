//go:build darwin

package update

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// F19: install.sh on macOS stops before installing anything once this Mac
// has moved to the Wantastic app (state committed/done and the direct app
// in /Applications). WT_ROOT points it at a temp root. The script is only
// run as a non-root user, where it can never get past its root check.
func TestInstallShStopsAfterMigration(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("never run install.sh as root in a test")
	}
	script, err := filepath.Abs("../../install.sh")
	if err != nil {
		t.Fatal(err)
	}
	run := func(root string, args ...string) string {
		cmd := exec.Command("/bin/sh", append([]string{script}, args...)...)
		cmd.Env = append(os.Environ(), "WT_ROOT="+root)
		out, _ := cmd.CombinedOutput()
		return string(out)
	}
	root := t.TempDir()
	stateDir := filepath.Join(root, "Library", "Application Support", "Wantastic")
	var s MigrationState
	s.To(PhaseDone, t0)
	if err := SaveMigrationState(StatePath(stateDir), s); err != nil {
		t.Fatal(err)
	}
	writeBundle(t, filepath.Join(root, "Applications"), DirectAppBundleID, "1.0.105", "100010599", "14.0")

	if out := run(root); !strings.Contains(out, "moved to the Wantastic app") {
		t.Fatalf("install did not stop:\n%s", out)
	}
	// --uninstall is not blocked (it reaches the root check instead).
	if out := run(root, "--uninstall"); strings.Contains(out, "moved to the Wantastic app") {
		t.Fatalf("uninstall blocked:\n%s", out)
	}
	// Not migrated: the guard stays out of the way.
	s.To(PhaseWaitingUser, t0)
	SaveMigrationState(StatePath(stateDir), s)
	if out := run(root); strings.Contains(out, "moved to the Wantastic app") || !strings.Contains(out, "needs root") {
		t.Fatalf("guard fired before a migration:\n%s", out)
	}
	// Migrated, but the app is gone: the daemon may come back.
	s.To(PhaseDone, t0)
	SaveMigrationState(StatePath(stateDir), s)
	os.RemoveAll(filepath.Join(root, "Applications", "Wantastic.app"))
	if out := run(root); strings.Contains(out, "moved to the Wantastic app") {
		t.Fatalf("guard fired without the app:\n%s", out)
	}
}
