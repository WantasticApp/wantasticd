//go:build !windows

// self-update.sh is the Unix updater; Windows updates in Go (install_windows.go).

package update

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestSelfUpdateRollsBackWhenRestartedServiceIsUnhealthy(t *testing.T) {
	root := t.TempDir()
	binDir := filepath.Join(root, "bin")
	packageDir := filepath.Join(root, "package")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(packageDir, 0o755); err != nil {
		t.Fatal(err)
	}

	writeExecutable := func(path, content string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(content), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	writeExecutable(filepath.Join(packageDir, "wantasticd"), "#!/bin/sh\necho 'wantasticd version v9.9.9'\n")
	archive := filepath.Join(root, "release.tar.gz")
	tar := exec.Command("tar", "-czf", archive, "-C", packageDir, "wantasticd")
	if output, err := tar.CombinedOutput(); err != nil {
		t.Fatalf("create test archive: %v: %s", err, output)
	}

	statePath := filepath.Join(root, "service-restarted")
	writeExecutable(filepath.Join(binDir, "uname"), `#!/bin/sh
if [ "${1:-}" = "-s" ]; then echo Linux; else echo x86_64; fi
`)
	writeExecutable(filepath.Join(binDir, "curl"), `#!/bin/sh
dest=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-o" ]; then dest="$2"; shift 2; continue; fi
  shift
done
cp "$WANTASTIC_TEST_ARCHIVE" "$dest"
printf 200
`)
	writeExecutable(filepath.Join(binDir, "systemctl"), `#!/bin/sh
case "${1:-}" in
  is-active) [ ! -f "$WANTASTIC_TEST_SERVICE_STATE" ] ;;
  restart) : > "$WANTASTIC_TEST_SERVICE_STATE" ;;
  *) exit 0 ;;
esac
`)

	target := filepath.Join(root, "wantasticd")
	writeExecutable(target, "#!/bin/sh\necho 'wantasticd version v1.0.14'\n")
	script, err := updateScript.ReadFile("self-update.sh")
	if err != nil {
		t.Fatalf("read embedded updater: %v", err)
	}
	scriptPath := filepath.Join(root, "self-update.sh")
	writeExecutable(scriptPath, string(script))

	// A backup copy cut short by a full flash (T2, 2026-11-12) is removed.
	writeExecutable(target+".previous.tmp", "partial")

	command := exec.Command("/bin/sh", scriptPath, "v9.9.9", target)
	command.Env = append(os.Environ(),
		"PATH="+binDir+":"+os.Getenv("PATH"),
		"WANTASTIC_TEST_ARCHIVE="+archive,
		"WANTASTIC_TEST_SERVICE_STATE="+statePath,
		"WANTASTIC_UPDATE_VERIFY_TIMEOUT=1",
	)
	output, runErr := command.CombinedOutput()
	if runErr == nil {
		t.Fatalf("unhealthy update unexpectedly succeeded: %s", output)
	}
	if !strings.Contains(string(output), "restoring previous binary") {
		t.Fatalf("rollback was not reported: %s", output)
	}

	restored, err := exec.Command(target, "version").CombinedOutput()
	if err != nil {
		t.Fatalf("run restored binary: %v: %s", err, restored)
	}
	if !strings.Contains(string(restored), "v1.0.14") {
		t.Fatalf("target was not rolled back: %s", restored)
	}
}

// Without room for the backup and the staged binary, the updater stops
// before writing anything, and says so.
func TestSelfUpdateRefusesWhenFlashIsFull(t *testing.T) {
	root := t.TempDir()
	binDir := filepath.Join(root, "bin")
	packageDir := filepath.Join(root, "package")
	for _, dir := range []string{binDir, packageDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	writeExecutable := func(path, content string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(content), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	writeExecutable(filepath.Join(packageDir, "wantasticd"), "#!/bin/sh\necho 'wantasticd version v9.9.9'\n")
	archive := filepath.Join(root, "release.tar.gz")
	if output, err := exec.Command("tar", "-czf", archive, "-C", packageDir, "wantasticd").CombinedOutput(); err != nil {
		t.Fatalf("create test archive: %v: %s", err, output)
	}
	writeExecutable(filepath.Join(binDir, "uname"), "#!/bin/sh\nif [ \"${1:-}\" = \"-s\" ]; then echo Linux; else echo x86_64; fi\n")
	writeExecutable(filepath.Join(binDir, "curl"), `#!/bin/sh
dest=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-o" ]; then dest="$2"; shift 2; continue; fi
  shift
done
cp "$WANTASTIC_TEST_ARCHIVE" "$dest"
printf 200
`)
	writeExecutable(filepath.Join(binDir, "df"), "#!/bin/sh\necho 'Filesystem 1024-blocks Used Available Capacity Mounted on'\necho '/dev/ubi0_3 61132 61132 0 100% /overlay'\n")
	writeExecutable(filepath.Join(binDir, "systemctl"), "#!/bin/sh\nexit 0\n")

	target := filepath.Join(root, "wantasticd")
	writeExecutable(target, "#!/bin/sh\necho 'wantasticd version v1.0.14'\n")
	script, err := updateScript.ReadFile("self-update.sh")
	if err != nil {
		t.Fatal(err)
	}
	scriptPath := filepath.Join(root, "self-update.sh")
	writeExecutable(scriptPath, string(script))

	writeExecutable(target+".previous.tmp", "partial") // left by an earlier full-flash attempt

	command := exec.Command("/bin/sh", scriptPath, "v9.9.9", target)
	command.Env = append(os.Environ(), "PATH="+binDir+":"+os.Getenv("PATH"), "WANTASTIC_TEST_ARCHIVE="+archive)
	output, runErr := command.CombinedOutput()
	if runErr == nil || !strings.Contains(string(output), "not enough space") {
		t.Fatalf("full flash must stop the update: %v %s", runErr, output)
	}
	if current, _ := exec.Command(target, "version").CombinedOutput(); !strings.Contains(string(current), "v1.0.14") {
		t.Fatalf("target must be untouched: %s", current)
	}
	leftovers, _ := filepath.Glob(filepath.Join(root, ".wantasticd.*"))
	if _, err := os.Stat(target + ".previous.tmp"); err == nil || len(leftovers) > 0 {
		t.Fatalf("no partial files may be left: %v", leftovers)
	}
}

func TestSelfUpdateStartsRegisteredInactiveSystemdUnit(t *testing.T) {
	root := t.TempDir()
	binDir := filepath.Join(root, "bin")
	packageDir := filepath.Join(root, "package")
	for _, dir := range []string{binDir, packageDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write := func(path, content string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(content), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(packageDir, "wantasticd"), "#!/bin/sh\necho 'wantasticd version v9.9.9'\n")
	archive := filepath.Join(root, "release.tar.gz")
	if out, err := exec.Command("tar", "-czf", archive, "-C", packageDir, "wantasticd").CombinedOutput(); err != nil {
		t.Fatalf("archive: %v: %s", err, out)
	}
	write(filepath.Join(binDir, "uname"), "#!/bin/sh\nif [ \"${1:-}\" = \"-s\" ]; then echo Linux; else echo armv7l; fi\n")
	state := filepath.Join(root, "started")
	write(filepath.Join(binDir, "systemctl"), `#!/bin/sh
case "$1" in
  is-active) [ -f "$WANTASTIC_TEST_SERVICE_STATE" ] ;;
  show) echo LoadState=loaded ;;
  restart) : > "$WANTASTIC_TEST_SERVICE_STATE" ;;
  *) exit 1 ;;
esac
`)
	target := filepath.Join(root, "wantasticd")
	write(target, "#!/bin/sh\necho 'wantasticd version v1.0.14'\n")
	script, err := updateScript.ReadFile("self-update.sh")
	if err != nil {
		t.Fatal(err)
	}
	scriptPath := filepath.Join(root, "self-update.sh")
	write(scriptPath, string(script))
	command := exec.Command("/bin/sh", scriptPath, "v9.9.9", target, archive)
	command.Env = append(os.Environ(), "PATH="+binDir+":"+os.Getenv("PATH"), "WANTASTIC_TEST_SERVICE_STATE="+state)
	out, err := command.CombinedOutput()
	if err != nil {
		t.Fatalf("inactive registered service update failed: %v: %s", err, out)
	}
	if !strings.Contains(string(out), "Restarting via systemd") {
		t.Fatalf("missing systemd restart: %s", out)
	}
	if _, err := os.Stat(state); err != nil {
		t.Fatalf("systemd restart not invoked: %v", err)
	}
	if current, _ := exec.Command(target, "version").CombinedOutput(); !strings.Contains(string(current), "v9.9.9") {
		t.Fatalf("new binary not retained: %s", current)
	}

	// A loaded unit must not be started beside an agent launched by hand.
	if err := os.Remove(state); err != nil {
		t.Fatal(err)
	}
	manualTarget := filepath.Join(root, "manual-wantasticd")
	write(manualTarget, "#!/bin/sh\necho 'wantasticd version v1.0.14'\n")
	procDir := filepath.Join(root, "proc")
	if err := os.MkdirAll(filepath.Join(procDir, "123"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(procDir, "123", "cmdline"), []byte(manualTarget+"\x00connect\x00"), 0o644); err != nil {
		t.Fatal(err)
	}
	manualReal, err := filepath.EvalSymlinks(manualTarget)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(manualReal, filepath.Join(procDir, "123", "exe")); err != nil {
		t.Fatal(err)
	}
	write(filepath.Join(binDir, "pidof"), "#!/bin/sh\necho 123\n")
	guarded := exec.Command("/bin/sh", scriptPath, "v9.9.9", manualTarget, archive)
	guarded.Env = append(os.Environ(),
		"PATH="+binDir+":"+os.Getenv("PATH"),
		"WANTASTIC_TEST_SERVICE_STATE="+state,
		"WANTASTIC_UPDATE_PROC_DIR="+procDir,
	)
	out, err = guarded.CombinedOutput()
	if err == nil || !strings.Contains(string(out), "running outside its inactive systemd unit") {
		t.Fatalf("manual agent was not protected: %v: %s", err, out)
	}
	if _, err := os.Stat(state); err == nil {
		t.Fatal("inactive service was started beside the manual agent")
	}
	if current, _ := exec.Command(manualTarget, "version").CombinedOutput(); !strings.Contains(string(current), "v1.0.14") {
		t.Fatalf("manual binary changed before preflight: %s", current)
	}
}

func TestSelfUpdateRejectsUnmanagedServiceBeforeSwap(t *testing.T) {
	root := t.TempDir()
	binDir := filepath.Join(root, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	write := func(path, content string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(content), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(binDir, "uname"), "#!/bin/sh\nif [ \"${1:-}\" = \"-s\" ]; then echo Linux; else echo armv7l; fi\n")
	write(filepath.Join(binDir, "systemctl"), "#!/bin/sh\nexit 1\n")
	target := filepath.Join(root, "wantasticd")
	write(target, "#!/bin/sh\necho 'wantasticd version v1.0.14'\n")
	script, err := updateScript.ReadFile("self-update.sh")
	if err != nil {
		t.Fatal(err)
	}
	scriptPath := filepath.Join(root, "self-update.sh")
	write(scriptPath, string(script))
	command := exec.Command("/bin/sh", scriptPath, "v9.9.9", target, filepath.Join(root, "missing-archive"))
	command.Env = append(os.Environ(),
		"PATH="+binDir+":"+os.Getenv("PATH"),
		"WANTASTIC_UPDATE_INIT_SCRIPT="+filepath.Join(root, "no-init-script"),
		"WANTASTIC_UPDATE_INITTAB="+filepath.Join(root, "no-inittab"),
	)
	out, err := command.CombinedOutput()
	if err == nil || !strings.Contains(string(out), "Register a service first") {
		t.Fatalf("unmanaged update should fail before replacement: %v: %s", err, out)
	}
	if strings.Contains(string(out), "Downloading") || strings.Contains(string(out), "Binary updated") {
		t.Fatalf("unmanaged update touched the binary: %s", out)
	}
	if current, _ := exec.Command(target, "version").CombinedOutput(); !strings.Contains(string(current), "v1.0.14") {
		t.Fatalf("original binary changed: %s", current)
	}
}

func TestSelfUpdateUsesBusyBoxRespawnInsteadOfRunningWrapper(t *testing.T) {
	root := t.TempDir()
	binDir := filepath.Join(root, "bin")
	procDir := filepath.Join(root, "proc")
	for _, dir := range []string{binDir, filepath.Join(procDir, "1"), filepath.Join(procDir, "100"), filepath.Join(procDir, "101")} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	write := func(path, content string, mode os.FileMode) {
		t.Helper()
		if err := os.WriteFile(path, []byte(content), mode); err != nil {
			t.Fatal(err)
		}
	}
	target := filepath.Join(root, "wantasticd")
	write(target, "#!/bin/sh\necho 'wantasticd version v9.9.9'\n", 0o755)
	write(filepath.Join(procDir, "1", "comm"), "init\n", 0o644)
	for _, pid := range []string{"100", "101"} {
		write(filepath.Join(procDir, pid, "cmdline"), target+"\x00connect\x00--config\x00/etc/wantastic\x00", 0o644)
		if err := os.Symlink(target, filepath.Join(procDir, pid, "exe")); err != nil {
			t.Fatal(err)
		}
	}
	marker := filepath.Join(root, "signaled")
	write(filepath.Join(binDir, "pidof"), "#!/bin/sh\nif [ -f \"$WANTASTIC_TEST_SIGNALLED\" ]; then echo 101; else echo 100; fi\n", 0o755)
	write(filepath.Join(binDir, "systemctl"), "#!/bin/sh\nexit 1\n", 0o755)
	write(filepath.Join(binDir, "uname"), "#!/bin/sh\nif [ \"${1:-}\" = \"-s\" ]; then echo Linux; else echo armv7l; fi\n", 0o755)
	initScript := filepath.Join(root, "init-wantasticd")
	write(initScript, "#!/bin/sh\nexec "+target+" connect --config /etc/wantastic\n", 0o755)
	inittab := filepath.Join(root, "inittab")
	write(inittab, "::respawn:"+initScript+"\n", 0o644)
	script, err := updateScript.ReadFile("self-update.sh")
	if err != nil {
		t.Fatal(err)
	}
	source := filepath.Join(root, "functions.sh")
	write(source, strings.TrimSuffix(string(script), "\nmain \"$@\"\n"), 0o644)
	probe := `
. "$WANTASTIC_TEST_FUNCTIONS"
TARGET_BIN="$WANTASTIC_TEST_TARGET"
TARGET_REAL="$WANTASTIC_TEST_TARGET"
VERSION=v9.9.9
kill() { : > "$WANTASTIC_TEST_SIGNALLED"; }
detect_service_manager || exit 11
[ "$SERVICE_MANAGER" = inittab ] || exit 12
restart_service || exit 13
service_is_running || exit 14
binary_reports_version "$VERSION" || exit 15
rm "$WANTASTIC_UPDATE_INITTAB"
SERVICE_MANAGER=""
detect_service_manager && exit 16
echo verified-inittab-respawn
`
	command := exec.Command("/bin/sh", "-c", probe)
	command.Env = append(os.Environ(),
		"PATH="+binDir+":"+os.Getenv("PATH"),
		"WANTASTIC_UPDATE_INIT_SCRIPT="+initScript,
		"WANTASTIC_UPDATE_INITTAB="+inittab,
		"WANTASTIC_UPDATE_PROC_DIR="+procDir,
		"WANTASTIC_TEST_FUNCTIONS="+source,
		"WANTASTIC_TEST_TARGET="+target,
		"WANTASTIC_TEST_SIGNALLED="+marker,
	)
	out, err := command.CombinedOutput()
	if err != nil || !strings.Contains(string(out), "verified-inittab-respawn") {
		t.Fatalf("BusyBox respawn was not verified: %v: %s", err, out)
	}
	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("old agent PID was not signaled: %v", err)
	}
}
