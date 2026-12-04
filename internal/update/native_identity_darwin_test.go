//go:build darwin

package update

import (
	"testing"

	"github.com/denisbrodbeck/machineid"

	"wantastic-agent/internal/auth"
)

// T5: after the .device-id seed, the embedded core (state-directory
// identity) presents the same device as the daemon (machineid identity):
// the same HashedDeviceID for claims and the same ProtectedDeviceID.
func TestSeededDeviceIDMatchesDaemonIdentity(t *testing.T) {
	if _, err := machineid.ID(); err != nil {
		t.Skipf("no machine id here: %v", err)
	}
	dir := t.TempDir()
	t.Setenv("WANTASTIC_STATE_DIR", dir)
	auth.UseStateDirIdentity(false)
	t.Cleanup(func() { auth.UseStateDirIdentity(false) })

	daemonHashed, err := auth.HashedDeviceID()
	if err != nil {
		t.Fatal(err)
	}
	daemonProtected, err := auth.ProtectedDeviceID("wantastic")
	if err != nil {
		t.Fatal(err)
	}

	m := &Migrator{StateDir: dir, MachineID: machineid.ID}
	if err := m.SeedDeviceID(); err != nil {
		t.Fatal(err)
	}
	auth.UseStateDirIdentity(true)
	coreHashed, err := auth.HashedDeviceID()
	if err != nil {
		t.Fatal(err)
	}
	coreProtected, err := auth.ProtectedDeviceID("wantastic")
	if err != nil {
		t.Fatal(err)
	}
	if coreHashed != daemonHashed || coreProtected != daemonProtected {
		t.Fatalf("identity differs after the seed:\n daemon %s %s\n core   %s %s", daemonHashed, daemonProtected, coreHashed, coreProtected)
	}

	// Without the seed the core would be another device.
	other := t.TempDir()
	t.Setenv("WANTASTIC_STATE_DIR", other)
	unseeded, err := auth.HashedDeviceID()
	if err != nil {
		t.Fatal(err)
	}
	if unseeded == daemonHashed {
		t.Fatal("an unseeded state directory matched the daemon")
	}
}
