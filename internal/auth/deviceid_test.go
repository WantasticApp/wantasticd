package auth

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"

	"github.com/denisbrodbeck/machineid"
)

// useStateDirIdentity turns state directory mode on for one test.
func useStateDirIdentity(t *testing.T, dir string) {
	t.Helper()
	t.Setenv("WANTASTIC_STATE_DIR", dir)
	t.Setenv("WANTASTIC_CONFIG_DIR", dir)
	UseStateDirIdentity(true)
	t.Cleanup(func() { UseStateDirIdentity(false) })
}

func hmacHex(key, msg string) string {
	mac := hmac.New(sha256.New, []byte(key))
	mac.Write([]byte(msg))
	return hex.EncodeToString(mac.Sum(nil))
}

// TestStateDirIdentityIsStoredAndStable: the first call stores a random ID
// in the state directory, later calls return the same device, and another
// state directory is another device.
func TestStateDirIdentityIsStoredAndStable(t *testing.T) {
	dir := t.TempDir()
	useStateDirIdentity(t, dir)
	first, err := HashedDeviceID()
	if err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(dir, fallbackIDFile))
	if err != nil {
		t.Fatalf("no ID stored in the state directory: %v", err)
	}
	if id := strings.TrimSpace(string(b)); len(id) != 32 || first != hmacHex(SharedSecret, id) {
		t.Fatalf("stored ID %q does not give %s", id, first)
	}
	// Windows has no Unix permission bits (files report 0666); the state
	// directory's ACL protects the ID there.
	if fi, _ := os.Stat(filepath.Join(dir, fallbackIDFile)); runtime.GOOS != "windows" && fi.Mode().Perm() != 0o600 {
		t.Errorf("ID file mode = %v, want 0600", fi.Mode().Perm())
	}
	protected, err := ProtectedDeviceID("wantastic")
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 3; i++ {
		if again, err := HashedDeviceID(); err != nil || again != first {
			t.Fatalf("call %d = %q, %v; want %q", i+2, again, err, first)
		}
		if again, err := ProtectedDeviceID("wantastic"); err != nil || again != protected {
			t.Fatalf("protected call %d = %q, %v; want %q", i+2, again, err, protected)
		}
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 1 {
		t.Errorf("state directory holds %d entries, want only %s", len(entries), fallbackIDFile)
	}

	useStateDirIdentity(t, t.TempDir())
	if other, err := HashedDeviceID(); err != nil || other == first {
		t.Fatalf("another state directory = %q, %v; want a different device", other, err)
	}
}

// TestStateDirIdentityComesFromTheFile: a stored ID is used as it is, for
// both forms of the identity.
func TestStateDirIdentityComesFromTheFile(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, fallbackIDFile), []byte("  0123456789ABCDEF0123456789abcdef \n"), 0o600); err != nil {
		t.Fatal(err)
	}
	useStateDirIdentity(t, dir)
	if got, err := HashedDeviceID(); err != nil || got != hmacHex(SharedSecret, "0123456789abcdef0123456789abcdef") {
		t.Fatalf("HashedDeviceID = %q, %v", got, err)
	}
	if got, err := ProtectedDeviceID("wantastic"); err != nil || got != hmacHex("0123456789ABCDEF0123456789abcdef", "wantastic") {
		t.Fatalf("ProtectedDeviceID = %q, %v", got, err)
	}
}

// TestStateDirIdentityReplacesEmptyFile: an empty ID file is not an ID.
func TestStateDirIdentityReplacesEmptyFile(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, fallbackIDFile), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	useStateDirIdentity(t, dir)
	first, err := HashedDeviceID()
	if err != nil {
		t.Fatal(err)
	}
	if again, err := HashedDeviceID(); err != nil || again != first {
		t.Fatalf("second call = %q, %v; want %q", again, err, first)
	}
}

// TestStateDirIdentityFailsWhenNotStorable: an ID that cannot be stored is
// an error, never a one-off ID the next process would not share.
func TestStateDirIdentityFailsWhenNotStorable(t *testing.T) {
	file := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(file, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	useStateDirIdentity(t, filepath.Join(file, "state"))
	if id, err := HashedDeviceID(); err == nil {
		t.Fatalf("HashedDeviceID = %q with no state directory", id)
	}
	if id, err := ProtectedDeviceID("wantastic"); err == nil {
		t.Fatalf("ProtectedDeviceID = %q with no state directory", id)
	}
}

// TestStateDirIdentityAcrossProcesses runs processes on one state
// directory, the app and its extension, several at once on a fresh
// directory: all are the same device, as this process is afterwards.
func TestStateDirIdentityAcrossProcesses(t *testing.T) {
	dir := t.TempDir()
	const n = 6
	ids := make([]string, n)
	var wg sync.WaitGroup
	for i := range ids {
		wg.Add(1)
		go func() {
			defer wg.Done()
			cmd := exec.Command(os.Args[0], "-test.run=^TestDeviceIDHelperProcess$")
			cmd.Env = append(os.Environ(), "WANTASTIC_DEVICE_ID_HELPER=1", "WANTASTIC_STATE_DIR="+dir, "WANTASTIC_CONFIG_DIR="+dir)
			out, err := cmd.Output()
			if err != nil {
				t.Errorf("helper %d: %v", i, err)
				return
			}
			for _, line := range strings.Split(string(out), "\n") {
				if id, ok := strings.CutPrefix(line, "device-id="); ok {
					ids[i] = id
				}
			}
		}()
	}
	wg.Wait()
	useStateDirIdentity(t, dir)
	want, err := HashedDeviceID()
	if err != nil {
		t.Fatal(err)
	}
	for i, id := range ids {
		if id != want {
			t.Errorf("process %d is %q, want %q", i, id, want)
		}
	}
	matches, _ := filepath.Glob(filepath.Join(dir, fallbackIDFile+".tmp-*"))
	if len(matches) > 0 {
		t.Errorf("temporary files left: %v", matches)
	}
}

// TestDeviceIDHelperProcess is the other process of
// TestStateDirIdentityAcrossProcesses.
func TestDeviceIDHelperProcess(t *testing.T) {
	if os.Getenv("WANTASTIC_DEVICE_ID_HELPER") != "1" {
		t.Skip("helper process")
	}
	UseStateDirIdentity(true)
	id, err := HashedDeviceID()
	if err != nil {
		t.Fatal(err)
	}
	fmt.Println("device-id=" + id)
}

// TestDaemonIdentityUnchanged: without state directory mode the identity is
// the machine's, as before, and nothing is stored in the state directory.
func TestDaemonIdentityUnchanged(t *testing.T) {
	raw, err := machineid.ID()
	if err != nil || strings.TrimSpace(raw) == "" {
		t.Skipf("no machine id here: %v", err)
	}
	dir := t.TempDir()
	t.Setenv("WANTASTIC_STATE_DIR", dir)
	UseStateDirIdentity(false)

	got, err := HashedDeviceID()
	if err != nil {
		t.Fatal(err)
	}
	if want := hmacHex(SharedSecret, strings.ToLower(strings.TrimSpace(raw))); got != want {
		t.Fatalf("HashedDeviceID = %q, want %q", got, want)
	}
	want, err := machineid.ProtectedID("wantastic")
	if err != nil {
		t.Fatal(err)
	}
	if got, err := ProtectedDeviceID("wantastic"); err != nil || got != want {
		t.Fatalf("ProtectedDeviceID = %q, %v; want %q", got, err, want)
	}
	if _, err := os.Stat(filepath.Join(dir, fallbackIDFile)); !os.IsNotExist(err) {
		t.Fatalf("the daemon stored a state directory ID: %v", err)
	}
}
