//go:build darwin

package update

// The macOS daemon's move to the native Wantastic app (docs/macos-native-
// migration.md section 2): download and verify the direct app, install it,
// open it for the user, hand the tunnel over under a lease, verify the
// takeover independently, then remove the daemon.
//
// Only the daemon uses this (cmd/wantasticd wires it into the agent). The
// embedded core links internal/update but never references the Migrator,
// and Linux and Windows have no Migrator at all.
//
// Off by default, twice over: a build without NativeAppPublicEDKey does
// nothing (migrate --now included), and with a key nothing happens until
// the owner publishes a signed mac/migration.json that includes the device.
//
// Every operation takes the migration lock (flock on migration/lock), loads
// state.json, changes it and saves it, so the hourly tick, the local API and
// `wantasticd migrate` never race, and a restart in any state resumes from
// the file.

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

//go:embed migrate-finish.sh
var migrateFinishScript []byte

// MigrateFinishScript is the embedded finish script (tests, `migrate`).
func MigrateFinishScript() []byte { return append([]byte(nil), migrateFinishScript...) }

const (
	directAppName = "Wantastic.app"
	// sysexRelPath is the system extension inside the app bundle.
	sysexRelPath = "Contents/Library/SystemExtensions/" + DirectTunnelBundleID + ".systemextension"
	// adminGID is macOS's admin group: a Finder drag-install's group.
	adminGID = 80
	// minMacOS is the app's deployment target.
	minMacOS = "14.0"
)

// CommandRunner runs a tool and returns its combined output. A non-zero exit
// is an error that implements ExitCode() int (*exec.ExitError does).
type CommandRunner func(ctx context.Context, name string, args ...string) ([]byte, error)

// Migrator drives the migration. Every field with a side effect is a seam,
// so the tests run it against temp directories and fake tools.
type Migrator struct {
	StateDir        string // /Library/Application Support/Wantastic
	ApplicationsDir string // /Applications
	LogDir          string // /Library/Logs/Wantastic
	BaseURL         string // https://get.wantastic.app
	HTTP            *http.Client
	// PublicKey verifies the appcast, the archive and migration.json; nil
	// turns the migration off.
	PublicKey ed25519.PublicKey

	Run            CommandRunner
	Now            func() time.Time
	MacOSVersion   func() string
	ConsoleUser    func() (uid int, ok bool)
	MachineID      func() (string, error)
	HashedDeviceID func() (string, error)
	// StartDetached starts the finish script in its own session, output to
	// logPath, and does not wait.
	StartDetached func(script string, args []string, logPath string) error
	// Chown sets the installed bundle's owner (console user, admin group).
	Chown func(path string, uid, gid int) error

	// RequireNotarization is the spctl "Notarized Developer ID" check; only
	// tests turn it off (ad-hoc fixtures cannot be notarized).
	RequireNotarization bool
	// Requirement returns the designated-requirement text a bundle must
	// satisfy; tests replace it to run the real codesign on fixtures.
	Requirement func(identifier string) string
	// Channels are extra appcast channels (beta for test Macs).
	Channels []string
	// DaemonPlist is the daemon's LaunchDaemon plist; RunAtLoad there means
	// the daemon was always-on (recorded at release for the app's on-demand).
	DaemonPlist string
	// NativeStopWait bounds how long a rollback waits for the native tunnel
	// to report Disconnected; NativePoll is the poll interval; RetryAfter is
	// when an unconfirmed rollback is tried again. Zero: the defaults.
	NativeStopWait, NativePoll, RetryAfter time.Duration

	mu         sync.Mutex
	leaseTimer *time.Timer
	tunnel     TunnelControl
}

// NewMigrator returns the production migrator for the daemon's state
// directory. It is nil-safe to use; with no public key it stays off.
func NewMigrator(stateDir string) *Migrator {
	pub, _ := ParsePublicEDKey(NativeAppPublicEDKey)
	return &Migrator{
		StateDir:            stateDir,
		ApplicationsDir:     "/Applications",
		LogDir:              "/Library/Logs/Wantastic",
		BaseURL:             defaultReleaseBaseURL,
		HTTP:                &http.Client{Timeout: 5 * time.Minute},
		PublicKey:           pub,
		Run:                 runCommand,
		Now:                 time.Now,
		MacOSVersion:        macOSVersion,
		ConsoleUser:         consoleUser,
		StartDetached:       startDetached,
		Chown:               chownTree,
		RequireNotarization: true,
		Requirement:         DeveloperIDRequirement,
		DaemonPlist:         "/Library/LaunchDaemons/com.wantastic.wantasticd.plist",
	}
}

// DeveloperIDRequirement is the code requirement of a Developer ID
// Application signature by our team for identifier (docs 2.2 step 5).
func DeveloperIDRequirement(identifier string) string {
	return TeamRequirement(identifier, NativeTeamID)
}

// TeamRequirement is DeveloperIDRequirement for any team (tests run it
// against a third-party notarized app).
func TeamRequirement(identifier, team string) string {
	return fmt.Sprintf(`anchor apple generic and identifier "%s" and certificate leaf[subject.OU] = "%s" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]`, identifier, team)
}

func (m *Migrator) migrationDir() string { return filepath.Join(m.StateDir, "migration") }
func (m *Migrator) statePath() string    { return StatePath(m.StateDir) }
func (m *Migrator) tokenPath() string    { return filepath.Join(m.migrationDir(), "token") }
func (m *Migrator) downloadDir() string  { return filepath.Join(m.migrationDir(), "download") }
func (m *Migrator) appPath() string      { return filepath.Join(m.ApplicationsDir, directAppName) }

// Enabled is nil when this build can verify downloads.
func (m *Migrator) Enabled() error {
	if m == nil || len(m.PublicKey) != ed25519.PublicKeySize {
		return ErrNoPublicKey
	}
	return nil
}

// withState runs fn under the migration lock on the loaded state and saves
// it when fn returns save = true.
func (m *Migrator) withState(fn func(s *MigrationState) (save bool, err error)) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := os.MkdirAll(m.migrationDir(), 0o755); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(m.migrationDir(), "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	s, loadErr := LoadMigrationState(m.statePath())
	if loadErr != nil {
		log.Printf("Migration: %v; starting over from idle", loadErr)
	}
	save, err := fn(&s)
	if save {
		if serr := SaveMigrationState(m.statePath(), s); serr != nil && err == nil {
			err = serr
		}
	}
	return err
}

// State returns the current state (for status and tests).
func (m *Migrator) State() MigrationState {
	s, _ := LoadMigrationState(m.statePath())
	return s
}

// Status is the /api/status object, nil when nothing ever happened.
func (m *Migrator) Status() any {
	if m == nil {
		return nil
	}
	s, err := LoadMigrationState(m.statePath())
	if err != nil || (s.State == PhaseIdle && s.LastError == "" && s.Since.IsZero()) {
		return nil
	}
	st := MigrationStatus{State: s.State, LastError: s.LastError}
	if !s.Since.IsZero() {
		st.Since = s.Since.UTC().Format(time.RFC3339)
	}
	return st
}

// ----------------------------------------------------------------------
// The tunnel guard (F19)
// ----------------------------------------------------------------------

// TunnelHold is non-nil while the daemon must keep its tunnel down:
// released (the native tunnel is starting under the lease, or a rollback is
// confirming it stopped), or committed or done unless the native tunnel is
// positively gone. No state file or an unreadable one fails open: the
// system extension refuses to start while a daemon is installed and the
// state does not hand it the device (apple/Sources/WantasticDirectKit
// ExtensionStartGuard), so the two never run together either way.
func (m *Migrator) TunnelHold() error {
	if m == nil {
		return nil
	}
	s, err := LoadMigrationState(m.statePath())
	if err != nil {
		return nil
	}
	switch s.State {
	case PhaseReleased:
		return fmt.Errorf("%w: handover in progress", ErrTunnelHeld)
	case PhaseCommitted, PhaseDone:
		if !m.nativeGone(context.Background()) {
			return fmt.Errorf("%w: state %s", ErrTunnelHeld, s.State)
		}
	}
	return nil
}

// ErrNativeStopUnverified: a rollback could not confirm that the native
// tunnel is down, so the daemon's tunnel stays down and it is retried.
var ErrNativeStopUnverified = errors.New("the Wantastic app's tunnel is not confirmed stopped")

// StartupHold runs when the daemon starts, before its tunnel comes up
// (docs F9, F19). A handover that was released when the daemon stopped is
// rolled back: the native tunnel is stopped and confirmed down first, then
// the state is aborted and the daemon comes up; when the stop cannot be
// confirmed the hold wraps ErrNativeStopUnverified and the caller retries.
// A committed one resumes the finish script and keeps the tunnel down;
// done keeps it down. Both release the hold only on positive evidence that
// the native tunnel is gone (system extension not activated, no direct
// VPN service up).
func (m *Migrator) StartupHold() error {
	if m == nil {
		return nil
	}
	if _, err := os.Stat(m.statePath()); err != nil {
		// Never migrated (every Mac today): nothing to check or create.
		return nil
	}
	s, err := LoadMigrationState(m.statePath())
	if err != nil {
		// Fail open on the daemon side; the extension fails closed.
		log.Printf("Migration: startup check: %v", err)
		return nil
	}
	ctx := context.Background()
	switch s.State {
	case PhaseReleased:
		if err := m.rollback(ctx, "the daemon restarted during the handover", nil); err != nil {
			return fmt.Errorf("%w: %w: %v", ErrTunnelHeld, ErrNativeStopUnverified, err)
		}
		log.Printf("Migration: daemon restarted while released; native tunnel stopped, tunnel up")
		return nil
	case PhaseCommitted:
		if !m.nativeGone(ctx) {
			if err := m.startFinish(); err != nil {
				log.Printf("Migration: finish script: %v", err)
			}
			return fmt.Errorf("%w: state committed", ErrTunnelHeld)
		}
	case PhaseDone:
		if !m.nativeGone(ctx) {
			return fmt.Errorf("%w: state done", ErrTunnelHeld)
		}
	}
	return nil
}

// nativeGone reports positive evidence that the native tunnel cannot run:
// the system extension is not activated and enabled, and no VPN service of
// the direct app is up. A tool error or an output it cannot read is not
// evidence: the answer is then false (the daemon keeps holding).
func (m *Migrator) nativeGone(ctx context.Context) bool {
	out, err := m.Run(ctx, "/usr/bin/systemextensionsctl", "list")
	if err != nil || !bytes.Contains(out, []byte("extension(s)")) {
		return false
	}
	if SysexActivated(string(out), NativeTeamID, DirectTunnelBundleID) {
		return false
	}
	out, err = m.Run(ctx, "/usr/sbin/scutil", "--nc", "list")
	if err != nil {
		return false
	}
	return VPNServicesDown(DirectVPNServices(string(out), DirectAppBundleID))
}

// verifiedDirectApp reports /Applications/Wantastic.app as our direct app,
// fully verified: both code signatures, our team's Developer ID
// requirement and notarization. The Info.plist alone is never trusted.
func (m *Migrator) verifiedDirectApp(ctx context.Context) error {
	id, err := m.bundleID(ctx, m.appPath())
	if err != nil {
		return err
	}
	if id != DirectAppBundleID {
		return fmt.Errorf("%s is %s", m.appPath(), id)
	}
	return m.verifyIdentity(ctx, m.appPath())
}

func (m *Migrator) plistValue(ctx context.Context, bundle, key string) (string, error) {
	out, err := m.Run(ctx, "/usr/bin/plutil", "-extract", key, "raw", "-o", "-", filepath.Join(bundle, "Contents", "Info.plist"))
	if err != nil {
		return "", fmt.Errorf("read %s of %s: %w", key, bundle, err)
	}
	return strings.TrimSpace(string(out)), nil
}

func (m *Migrator) bundleID(ctx context.Context, bundle string) (string, error) {
	if _, err := os.Stat(filepath.Join(bundle, "Contents", "Info.plist")); err != nil {
		return "", err
	}
	return m.plistValue(ctx, bundle, "CFBundleIdentifier")
}

// ----------------------------------------------------------------------
// The hourly step
// ----------------------------------------------------------------------

// Step runs at most one migration step and reports whether it did work
// that should take the place of this tick's daemon update (a download and
// install). force skips the rollout file (migrate --now).
func (m *Migrator) Step(ctx context.Context) bool {
	if m.Enabled() != nil {
		return false
	}
	worked, restore := false, false
	err := m.withState(func(s *MigrationState) (bool, error) {
		w, save, r := m.step(ctx, s)
		worked, restore = w, r
		return save, nil
	})
	if err != nil {
		log.Printf("Migration: %v", err)
	}
	// Outside the lock: the rollback takes it itself, and waits for the
	// native tunnel to stop.
	if restore {
		m.mu.Lock()
		tc := m.tunnel
		m.mu.Unlock()
		_ = m.rollback(ctx, "lease expired without a commit", tc)
	}
	m.afterStep()
	return worked
}

// afterStep starts what must run outside the lock.
func (m *Migrator) afterStep() {
	s := m.State()
	if s.State == PhaseCommitted {
		if err := m.startFinish(); err != nil {
			log.Printf("Migration: finish script: %v", err)
		}
	}
}

// step changes s for one tick. restore asks the caller to bring the
// daemon's tunnel back once the lock is released.
func (m *Migrator) step(ctx context.Context, s *MigrationState) (worked, save, restore bool) {
	now := m.Now()
	switch s.State {
	case PhaseIdle, PhaseDownloading:
		if s.InBackoff(now) {
			return false, false, false
		}
		if block, reason := m.eligible(ctx, s.Forced); block != "" || reason != "" {
			if block != "" {
				s.LastError = reason
				s.NextAttempt = now.Add(BlockedRecheck)
				if block == PhaseBlockedNoGUIUser {
					s.NextAttempt = now.Add(time.Hour)
				}
				s.To(block, now)
				return false, true, false
			}
			return false, s.State != PhaseIdle, false
		}
		channels := append([]string(nil), m.Channels...)
		if !s.Forced {
			channel, floorMoved, err := m.checkRollout(ctx, s)
			if err != nil {
				if !errors.Is(err, errRolloutOff) {
					log.Printf("Migration: rollout: %v", err)
				}
				return false, floorMoved, false
			}
			if channel != "" {
				channels = append(channels, channel)
			}
		}
		s.To(PhaseDownloading, now)
		_ = SaveMigrationState(m.statePath(), *s)
		if err := m.downloadAndInstall(ctx, s, channels); err != nil {
			log.Printf("Migration: install failed: %v", err)
			s.Fail(err, now)
			return true, true, false
		}
		s.Failures, s.NextAttempt, s.LastError = 0, time.Time{}, ""
		s.To(PhaseInstalled, now)
		m.prompt(ctx, s, now)
		return true, true, false
	case PhaseInstalled:
		m.prompt(ctx, s, now)
		return false, true, false
	case PhaseWaitingUser:
		if m.appTrashed(ctx) {
			s.TrashedAt, s.Refusals = now, s.Refusals+1
			s.LastError = "the Wantastic app was removed"
			s.To(PhaseDeferred, now)
			return false, true, false
		}
		if s.ShouldDefer(now) {
			s.To(PhaseDeferred, now)
			s.LastPrompt = now
			return false, true, false
		}
		if s.RepromptDue(now) && !s.InBackoff(now) {
			m.prompt(ctx, s, now)
			return false, true, false
		}
	case PhaseReady:
		// The app quit after ready, or a handover was aborted: back to the
		// reprompt schedule instead of waiting for an app that is gone.
		if now.Sub(s.Since) >= ReadyStale {
			s.To(PhaseWaitingUser, now)
			if s.RepromptDue(now) && !s.InBackoff(now) {
				m.prompt(ctx, s, now)
			}
			return false, true, false
		}
	case PhaseReleased:
		// The rollback (outside the lock) stops the native tunnel and
		// confirms it down before the state is aborted.
		if s.LeaseExpired(now) || s.RollingBack {
			return false, false, true
		}
	case PhaseDeferred:
		if !s.TrashedAt.IsZero() {
			// Removed by the user: offered once more after 30 days;
			// repeated refusal is final (migrate --now still works).
			if s.Refusals < 2 && now.Sub(s.TrashedAt) >= TrashedRetryAfter {
				s.WaitingSince, s.Prompts = time.Time{}, 0
				s.To(PhaseIdle, now)
				return false, true, false
			}
			return false, false, false
		}
		if s.DeferredReminderDue(now) {
			m.openApp(ctx)
			s.LastPrompt = now
			return false, true, false
		}
	default:
		if s.State.Blocked() && !s.InBackoff(now) {
			s.To(PhaseIdle, now)
			s.NextAttempt = time.Time{}
			return false, true, false
		}
	}
	return false, false, false
}

// prompt opens the app for the console user and moves to waiting_user.
func (m *Migrator) prompt(ctx context.Context, s *MigrationState, now time.Time) {
	s.To(PhaseWaitingUser, now)
	if err := m.openApp(ctx); err != nil {
		log.Printf("Migration: open the app: %v", err)
		return
	}
	s.Prompted(now)
}

// appTrashed: the app this migration installed is gone.
func (m *Migrator) appTrashed(ctx context.Context) bool {
	_, err := os.Stat(m.appPath())
	return errors.Is(err, fs.ErrNotExist)
}

// eligible checks everything but the rollout (docs 2.1). A blocked phase
// means "stay on the daemon and re-check"; a bare reason means "not now"
// (opt-out marker) without a state change.
func (m *Migrator) eligible(ctx context.Context, forced bool) (MigrationPhase, string) {
	if v := m.MacOSVersion(); v == "" || CompareDottedVersions(v, minMacOS) < 0 {
		return PhaseBlockedOldMacOS, "macOS " + v + " is older than " + minMacOS
	}
	if _, err := os.Stat(filepath.Join(m.StateDir, "no-native")); err == nil {
		return "", "opted out (no-native)"
	}
	if id, err := m.bundleID(ctx, m.appPath()); err == nil && id != DirectAppBundleID {
		return PhaseBlockedForeignApp, m.appPath() + " is " + id
	} else if err != nil && !errors.Is(err, fs.ErrNotExist) {
		if _, statErr := os.Stat(m.appPath()); statErr == nil {
			return PhaseBlockedForeignApp, m.appPath() + " is not a readable app bundle"
		}
	}
	// A logged-in GUI user before anything is installed (docs 2.4 step 1).
	if _, ok := m.ConsoleUser(); !ok {
		return PhaseBlockedNoGUIUser, "no user is logged in"
	}
	return "", ""
}

// checkRollout fetches and verifies mac/migration.json and returns the
// channel it names. Absent or not including this device: errRolloutOff. A
// file that is stale, from the future or older than one accepted before is
// an error (off). floorMoved reports that s.RolloutIssuedAt advanced (the
// caller saves it, kill switch included).
func (m *Migrator) checkRollout(ctx context.Context, s *MigrationState) (channel string, floorMoved bool, err error) {
	body, status, err := m.fetch(ctx, m.BaseURL+"/mac/migration.json", maxFeedBytes)
	if err != nil {
		return "", false, err
	}
	if status == http.StatusNotFound || status == http.StatusForbidden {
		return "", false, errRolloutOff
	}
	if status != http.StatusOK {
		return "", false, fmt.Errorf("migration.json: status %d", status)
	}
	r, err := ParseRollout(body, m.PublicKey)
	if err != nil {
		return "", false, err
	}
	if err := r.Fresh(m.Now(), s.RolloutIssuedAt); err != nil {
		return "", false, err
	}
	if r.IssuedAt.After(s.RolloutIssuedAt) {
		s.RolloutIssuedAt = r.IssuedAt
		floorMoved = true
	}
	id, err := m.HashedDeviceID()
	if err != nil {
		return "", floorMoved, err
	}
	if !r.Includes(RolloutBucket(id)) {
		return "", floorMoved, errRolloutOff
	}
	return r.Channel, floorMoved, nil
}

func (m *Migrator) fetch(ctx context.Context, url string, limit int64) ([]byte, int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Cache-Control", "no-cache")
	resp, err := m.HTTP.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return nil, resp.StatusCode, err
	}
	if int64(len(body)) > limit {
		return nil, resp.StatusCode, fmt.Errorf("%s: larger than %d bytes", url, limit)
	}
	return body, resp.StatusCode, nil
}

// ----------------------------------------------------------------------
// Download, verify, install (docs 2.2, 2.4 step 1)
// ----------------------------------------------------------------------

func (m *Migrator) downloadAndInstall(ctx context.Context, s *MigrationState, channels []string) error {
	feed, status, err := m.fetch(ctx, m.BaseURL+"/mac/appcast.xml", maxFeedBytes)
	if err != nil {
		return err
	}
	if status != http.StatusOK {
		return fmt.Errorf("appcast: status %d", status)
	}
	content, err := VerifySignedFeed(feed, m.PublicKey)
	if err != nil {
		return err
	}
	items, err := ParseAppcast(content)
	if err != nil {
		return err
	}
	item, ok := SelectItem(items, m.MacOSVersion(), channels...)
	if !ok {
		return errors.New("appcast has no item for this Mac")
	}
	// Already installed at this version or newer (a restart after the
	// rename, or Sparkle updated it): nothing to download, but only for an
	// app that verifies completely. One that does not is replaced below.
	if verr := m.verifiedDirectApp(ctx); verr == nil {
		if have, err := m.plistValue(ctx, m.appPath(), "CFBundleVersion"); err == nil {
			h, _ := strconv.ParseUint(have, 10, 64)
			w, _ := strconv.ParseUint(item.BundleVersion, 10, 64)
			if h >= w {
				s.AppVersion, s.AppBundleVersion = item.ShortVersion, have
				return m.afterInstall()
			}
		}
	} else if !errors.Is(verr, fs.ErrNotExist) {
		log.Printf("Migration: the installed app is not used: %v", verr)
	}

	if err := os.RemoveAll(m.downloadDir()); err != nil {
		return err
	}
	if err := os.MkdirAll(m.downloadDir(), 0o700); err != nil {
		return err
	}
	defer os.RemoveAll(m.downloadDir())
	archive := filepath.Join(m.downloadDir(), "Wantastic.zip")
	if err := m.download(ctx, item.URL, archive, item.Length); err != nil {
		return err
	}
	if err := VerifyArchiveFile(archive, item, m.PublicKey); err != nil {
		return err
	}

	staging, err := m.makeStaging()
	if err != nil {
		return err
	}
	defer os.RemoveAll(staging)
	if out, err := m.Run(ctx, "/usr/bin/ditto", "-x", "-k", archive, staging); err != nil {
		return fmt.Errorf("unpack: %v: %s", err, bytes.TrimSpace(out))
	}
	staged := filepath.Join(staging, directAppName)
	if err := m.VerifyBundle(ctx, staged, item); err != nil {
		return err
	}
	uid, ok := m.ConsoleUser()
	if !ok {
		return errors.New("no user is logged in")
	}
	if err := m.Chown(staged, uid, adminGID); err != nil {
		return fmt.Errorf("owner: %w", err)
	}
	if err := m.installStaged(ctx, staging, staged); err != nil {
		return err
	}
	s.AppVersion, s.AppBundleVersion = item.ShortVersion, item.BundleVersion
	return m.afterInstall()
}

// afterInstall seeds the device ID and creates the handover token.
func (m *Migrator) afterInstall() error {
	if err := m.SeedDeviceID(); err != nil {
		return err
	}
	_, err := m.ensureToken()
	return err
}

func (m *Migrator) download(ctx context.Context, url, dest string, length int64) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	resp, err := m.HTTP.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("download %s: status %s", url, resp.Status)
	}
	f, err := os.OpenFile(dest, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	n, copyErr := io.Copy(f, io.LimitReader(resp.Body, maxReleaseArchiveBytes+1))
	if err := f.Close(); copyErr == nil {
		copyErr = err
	}
	if copyErr != nil {
		return copyErr
	}
	if n > maxReleaseArchiveBytes {
		return fmt.Errorf("archive exceeds %d bytes", maxReleaseArchiveBytes)
	}
	if n != length {
		return fmt.Errorf("archive is %d bytes, appcast says %d", n, length)
	}
	return nil
}

// makeStaging creates <state dir>/migration/staging-<rand> (0700): the
// archive is unpacked, verified and given its owner where no other user can
// reach it, and only the finished bundle is renamed into /Applications
// (admin-writable, so staging there would let an admin swap the directory
// between the checks and the chown). The state directory is on the same
// Data volume as /Applications, so the install stays one rename; a rename
// across volumes fails (EXDEV), never falls back. Every directory on the way
// must be a real directory owned by this process's user (root) and not
// writable by group or others. Leftovers of a killed run are removed first.
func (m *Migrator) makeStaging() (string, error) {
	for _, dir := range []string{m.StateDir, m.migrationDir()} {
		if err := checkPrivateDir(dir); err != nil {
			return "", err
		}
	}
	if old, _ := filepath.Glob(filepath.Join(m.migrationDir(), "staging-*")); len(old) > 0 {
		for _, dir := range old {
			os.RemoveAll(dir)
		}
	}
	staging, err := os.MkdirTemp(m.migrationDir(), "staging-")
	if err != nil {
		return "", err
	}
	if err := checkPrivateDir(staging); err != nil {
		os.RemoveAll(staging)
		return "", err
	}
	return staging, nil
}

// checkPrivateDir requires path to be a directory (not a symlink) owned by
// this process's user and not writable by group or others.
func checkPrivateDir(path string) error {
	fi, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !fi.IsDir() {
		return fmt.Errorf("%s is not a directory", path)
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok || int(st.Uid) != os.Geteuid() {
		return fmt.Errorf("%s is not owned by uid %d", path, os.Geteuid())
	}
	if fi.Mode().Perm()&0o022 != 0 {
		return fmt.Errorf("%s is writable by group or others (%v)", path, fi.Mode().Perm())
	}
	return nil
}

// installStaged renames the verified bundle into /Applications. A foreign
// bundle there is never touched; an older direct app is moved aside first
// (rename cannot replace a non-empty directory) and removed after.
func (m *Migrator) installStaged(ctx context.Context, staging, staged string) error {
	dest := m.appPath()
	var aside string
	if _, err := os.Lstat(dest); err == nil {
		id, err := m.bundleID(ctx, dest)
		if err != nil || id != DirectAppBundleID {
			return fmt.Errorf("%s holds another app (%s): not replaced", dest, id)
		}
		aside = filepath.Join(staging, "previous-"+directAppName)
		if err := os.Rename(dest, aside); err != nil {
			return fmt.Errorf("move the previous app aside: %w", err)
		}
	}
	if err := os.Rename(staged, dest); err != nil {
		if aside != "" {
			_ = os.Rename(aside, dest)
		}
		if errors.Is(err, syscall.EXDEV) {
			return fmt.Errorf("install: the state directory and %s are on different volumes: %w", m.ApplicationsDir, err)
		}
		return fmt.Errorf("install: %w", err)
	}
	return nil
}

// VerifyBundle checks a staged app completely before it is installed
// (docs 2.2 step 5): both code signatures, the Developer ID requirement
// for our team and IDs, notarization, and the versions the appcast names.
func (m *Migrator) VerifyBundle(ctx context.Context, app string, item AppcastItem) error {
	if err := m.verifyIdentity(ctx, app); err != nil {
		return err
	}
	return m.verifyVersions(ctx, app, item)
}

// verifyIdentity is VerifyBundle without the version match (an installed
// app may be newer than the appcast item): the system extension is there,
// both signatures verify strictly and satisfy our team's Developer ID
// requirement, and the app is notarized.
func (m *Migrator) verifyIdentity(ctx context.Context, app string) error {
	sysex := filepath.Join(app, sysexRelPath)
	if _, err := os.Stat(sysex); err != nil {
		return fmt.Errorf("no system extension in the app: %w", err)
	}
	for _, target := range []struct{ path, id string }{{app, DirectAppBundleID}, {sysex, DirectTunnelBundleID}} {
		if out, err := m.Run(ctx, "/usr/bin/codesign", "--verify", "--deep", "--strict", target.path); err != nil {
			return fmt.Errorf("codesign %s: %v: %s", filepath.Base(target.path), err, bytes.TrimSpace(out))
		}
		if err := CheckRequirement(ctx, m.Run, target.path, m.Requirement(target.id)); err != nil {
			return err
		}
	}
	if m.RequireNotarization {
		if err := CheckNotarized(ctx, m.Run, app); err != nil {
			return err
		}
	}
	return nil
}

func (m *Migrator) verifyVersions(ctx context.Context, app string, item AppcastItem) error {
	short, err := m.plistValue(ctx, app, "CFBundleShortVersionString")
	if err != nil {
		return err
	}
	build, err := m.plistValue(ctx, app, "CFBundleVersion")
	if err != nil {
		return err
	}
	if (item.ShortVersion != "" && short != item.ShortVersion) || build != item.BundleVersion {
		return fmt.Errorf("app is %s (%s), appcast says %s (%s)", short, build, item.ShortVersion, item.BundleVersion)
	}
	if min, err := m.plistValue(ctx, app, "LSMinimumSystemVersion"); err == nil && min != "" {
		if CompareDottedVersions(min, m.MacOSVersion()) > 0 {
			return fmt.Errorf("app needs macOS %s", min)
		}
	}
	return nil
}

// ErrRequirementNotMet is a signature that does not satisfy the requirement
// (codesign exit status 3), as opposed to a failure to check it.
var ErrRequirementNotMet = errors.New("code signature does not satisfy the requirement")

// CheckRequirement runs codesign --verify -R =<requirement>: "-R" and the
// "="-prefixed text are separate arguments (the leading "=" makes it
// requirement text rather than a file path). Exit 3 is a rejection; any
// other failure is an error. Neither is ever a pass.
func CheckRequirement(ctx context.Context, run CommandRunner, path, requirement string) error {
	out, err := run(ctx, "/usr/bin/codesign", "--verify", "-R", "="+requirement, path)
	if err == nil {
		return nil
	}
	var ec interface{ ExitCode() int }
	if errors.As(err, &ec) && ec.ExitCode() == 3 && bytes.Contains(out, []byte("failed to satisfy")) {
		return fmt.Errorf("%s: %w", filepath.Base(path), ErrRequirementNotMet)
	}
	return fmt.Errorf("codesign requirement check of %s: %v: %s", filepath.Base(path), err, bytes.TrimSpace(out))
}

// CheckNotarized requires spctl to accept the app as notarized Developer ID.
// The ticket is stapled, so this works offline. The daemon downloaded the
// archive itself (no quarantine attribute), so Gatekeeper would not assess
// it at first launch: this is that assessment.
func CheckNotarized(ctx context.Context, run CommandRunner, app string) error {
	out, err := run(ctx, "/usr/sbin/spctl", "--assess", "--type", "execute", "-vv", app)
	if err != nil {
		return fmt.Errorf("spctl rejected %s: %s", filepath.Base(app), bytes.TrimSpace(out))
	}
	text := string(out)
	if !strings.Contains(text, ": accepted") || !strings.Contains(text, "source=Notarized Developer ID") {
		return fmt.Errorf("spctl: %s is not notarized Developer ID: %s", filepath.Base(app), strings.TrimSpace(text))
	}
	return nil
}

// SeedDeviceID writes the daemon's raw machine ID into <state dir>/.device-id
// when absent, so the native core (state-directory identity) presents the
// same device as the daemon (docs section 0).
func (m *Migrator) SeedDeviceID() error {
	path := filepath.Join(m.StateDir, ".device-id")
	if data, err := os.ReadFile(path); err == nil && strings.TrimSpace(string(data)) != "" {
		return nil
	}
	id, err := m.MachineID()
	if err != nil {
		return fmt.Errorf("machine id: %w", err)
	}
	id = strings.TrimSpace(id)
	if id == "" {
		return errors.New("machine id is empty")
	}
	tmp, err := os.CreateTemp(m.StateDir, ".device-id.tmp-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.WriteString(id + "\n"); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmp.Name(), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

// ensureToken creates migration/token (32 random bytes, hex, root 0600).
func (m *Migrator) ensureToken() (string, error) {
	if data, err := os.ReadFile(m.tokenPath()); err == nil && len(bytes.TrimSpace(data)) == 64 {
		return string(bytes.TrimSpace(data)), nil
	}
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	tok := hex.EncodeToString(b)
	if err := os.WriteFile(m.tokenPath(), []byte(tok+"\n"), 0o600); err != nil {
		return "", err
	}
	return tok, os.Chmod(m.tokenPath(), 0o600)
}

// openApp opens the direct app in migration mode for the console user. The
// daemon never shows UI itself.
func (m *Migrator) openApp(ctx context.Context) error {
	uid, ok := m.ConsoleUser()
	if !ok {
		return errors.New("no user is logged in")
	}
	out, err := m.Run(ctx, "/bin/launchctl", "asuser", strconv.Itoa(uid), "/usr/bin/open", "-b", DirectAppBundleID, "--args", "--migrate")
	if err != nil {
		return fmt.Errorf("%v: %s", err, bytes.TrimSpace(out))
	}
	return nil
}

// ----------------------------------------------------------------------
// The handover API (docs 2.4 steps 3-6): /api/migration/{ready,release,
// commit,abort}. Every call needs the token; browser requests are refused.
// ----------------------------------------------------------------------

// ServeMigration serves one /api/migration/* request.
func (m *Migrator) ServeMigration(w http.ResponseWriter, r *http.Request, tc TunnelControl) {
	if m == nil || m.Enabled() != nil {
		http.NotFound(w, r)
		return
	}
	if r.Header.Get("Origin") != "" {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !m.tokenOK(r.Header.Get(MigrationTokenHeader)) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	var err error
	code := http.StatusOK
	switch strings.TrimPrefix(r.URL.Path, "/api/migration/") {
	case "ready":
		code, err = m.ready()
	case "release":
		code, err = m.release(tc)
	case "commit":
		code, err = m.commit(r.Context(), tc)
	case "abort":
		code, err = m.abort("aborted by the app", tc)
	default:
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	reply := map[string]any{"state": m.State().State}
	if err != nil {
		reply["error"] = err.Error()
	}
	_ = json.NewEncoder(w).Encode(reply)
}

func (m *Migrator) tokenOK(got string) bool {
	want, err := os.ReadFile(m.tokenPath())
	if err != nil {
		return false
	}
	w := bytes.TrimSpace(want)
	g := []byte(strings.TrimSpace(got))
	return len(w) == 64 && subtle.ConstantTimeCompare(w, g) == 1
}

func (m *Migrator) ready() (int, error) {
	code := http.StatusOK
	err := m.withState(func(s *MigrationState) (bool, error) {
		switch s.State {
		case PhaseInstalled, PhaseWaitingUser, PhaseDeferred, PhaseReady:
			s.LastError = ""
			s.To(PhaseReady, m.Now())
			return true, nil
		}
		code = http.StatusConflict
		return false, fmt.Errorf("not ready in state %s", s.State)
	})
	return code, err
}

func (m *Migrator) release(tc TunnelControl) (int, error) {
	if tc == nil {
		return http.StatusServiceUnavailable, errors.New("the daemon's tunnel is not running")
	}
	code := http.StatusOK
	var releaseErr error
	err := m.withState(func(s *MigrationState) (bool, error) {
		now := m.Now()
		if s.State != PhaseReady {
			code = http.StatusConflict
			return false, fmt.Errorf("release needs state ready, not %s", s.State)
		}
		if !s.ReleaseAllowed(now) {
			code = http.StatusTooManyRequests
			return false, errors.New("one release per 10 minutes")
		}
		// Saved before the tunnel goes down: from now on the daemon's
		// Connect and account changes are refused.
		s.Release(now)
		s.AlwaysOn = m.daemonAlwaysOn(context.Background())
		if err := SaveMigrationState(m.statePath(), *s); err != nil {
			code = http.StatusInternalServerError
			return false, err
		}
		releaseErr = tc.ReleaseTunnel()
		return false, nil
	})
	if err != nil {
		return code, err
	}
	m.mu.Lock()
	m.tunnel = tc
	m.mu.Unlock()
	if releaseErr != nil {
		// The same path as every other rollback: the state says aborted
		// before the daemon's tunnel is restored (Connect checks it).
		if rerr := m.rollback(context.Background(), "release failed: "+releaseErr.Error(), tc); rerr != nil {
			log.Printf("Migration: rollback after a failed release: %v", rerr)
		}
		return http.StatusInternalServerError, releaseErr
	}
	m.startLease(tc)
	return http.StatusOK, nil
}

// daemonAlwaysOn reports RunAtLoad in the daemon's LaunchDaemon plist: the
// daemon brought its tunnel up at every boot, so the app turns on-demand on
// after the move (every daemon install.sh wrote has it).
func (m *Migrator) daemonAlwaysOn(ctx context.Context) bool {
	if m.DaemonPlist == "" {
		return false
	}
	if _, err := os.Stat(m.DaemonPlist); err != nil {
		return false
	}
	out, err := m.Run(ctx, "/usr/bin/plutil", "-extract", "RunAtLoad", "raw", "-o", "-", m.DaemonPlist)
	return err == nil && strings.TrimSpace(string(out)) == "true"
}

// startLease aborts the handover when no commit comes within the lease. The
// lease runs here, so a crashed or quit app never leaves the Mac without a
// tunnel for longer than LeaseDuration (plus the native stop check).
func (m *Migrator) startLease(tc TunnelControl) {
	m.armTimer(LeaseDuration+time.Second, tc)
}

// armTimer (re)starts the timer that runs leaseCheck after d.
func (m *Migrator) armTimer(d time.Duration, tc TunnelControl) {
	m.mu.Lock()
	if tc != nil {
		m.tunnel = tc
	}
	if m.leaseTimer != nil {
		m.leaseTimer.Stop()
	}
	m.leaseTimer = time.AfterFunc(d, func() { m.leaseCheck() })
	m.mu.Unlock()
}

func (m *Migrator) stopLease() {
	m.mu.Lock()
	if m.leaseTimer != nil {
		m.leaseTimer.Stop()
		m.leaseTimer = nil
	}
	m.mu.Unlock()
}

// leaseCheck rolls back an expired lease, or retries a rollback that could
// not confirm the native tunnel down.
func (m *Migrator) leaseCheck() {
	s := m.State()
	if s.State != PhaseReleased || !(s.LeaseExpired(m.Now()) || s.RollingBack) {
		return
	}
	m.mu.Lock()
	tc := m.tunnel
	m.mu.Unlock()
	if err := m.rollback(context.Background(), "lease expired without a commit", tc); err == nil {
		log.Printf("Migration: lease expired; the native tunnel is stopped and the daemon's tunnel comes back")
	}
}

// rollback ends a released handover without a commit. One WireGuard key,
// one live tunnel, so the order is fixed:
//
//  1. mark the state rolling back (still released: the daemon's Connect
//     stays refused, a commit is refused, and the system extension refuses
//     to start the native tunnel again);
//  2. stop the direct app's VPN service (scutil --nc stop, as root) and
//     wait until scutil reports it Disconnected, bounded by NativeStopWait;
//  3. only then save the aborted state (ready, or waiting_user after
//     MaxHandoverAttempts);
//  4. and restore the daemon's tunnel (tc nil at daemon start: the normal
//     start brings it up).
//
// When step 2 cannot confirm the stop, the state stays released and rolling
// back, the daemon's tunnel stays down, and the rollback is retried after
// RetryAfter. Not released: nothing to do.
func (m *Migrator) rollback(ctx context.Context, why string, tc TunnelControl) error {
	marked := false
	if err := m.withState(func(s *MigrationState) (bool, error) {
		if s.State != PhaseReleased {
			return false, nil
		}
		marked = true
		if s.RollingBack {
			return false, nil
		}
		s.RollingBack = true
		return true, nil
	}); err != nil {
		m.armTimer(m.retryAfter(), tc)
		return err
	}
	if !marked {
		return nil
	}
	if err := m.stopNativeTunnel(ctx); err != nil {
		log.Printf("Migration: %s: %v; the daemon's tunnel stays down, retrying in %s", why, err, m.retryAfter())
		m.armTimer(m.retryAfter(), tc)
		return err
	}
	aborted := false
	if err := m.withState(func(s *MigrationState) (bool, error) {
		if s.State != PhaseReleased || !s.RollingBack {
			return false, nil
		}
		s.Abort(why, m.Now())
		aborted = true
		return true, nil
	}); err != nil {
		// Not saved: restoring now would meet a released state (and could
		// overlap a native restart the extension would then allow).
		m.armTimer(m.retryAfter(), tc)
		return err
	}
	if !aborted {
		return nil
	}
	m.stopLease()
	if tc != nil {
		if err := tc.RestoreTunnel(); err != nil {
			log.Printf("Migration: restore the tunnel: %v", err)
			return err
		}
	}
	return nil
}

func (m *Migrator) retryAfter() time.Duration {
	if m.RetryAfter > 0 {
		return m.RetryAfter
	}
	return 30 * time.Second
}

// stopNativeTunnel stops every VPN service of the direct app that is not
// Disconnected (or Invalid) and returns once scutil reports all of them
// down; no such service counts as down. The store app's service
// ([VPN:app.wantastic.mac]) is never touched. Errors and timeouts wrap
// ErrNativeStopUnverified.
func (m *Migrator) stopNativeTunnel(ctx context.Context) error {
	wait, poll := m.NativeStopWait, m.NativePoll
	if wait <= 0 {
		wait = 20 * time.Second
	}
	if poll <= 0 {
		poll = 500 * time.Millisecond
	}
	deadline := time.Now().Add(wait)
	last := ""
	for {
		out, err := m.Run(ctx, "/usr/sbin/scutil", "--nc", "list")
		if err != nil {
			last = fmt.Sprintf("scutil: %v", err)
		} else {
			svcs := DirectVPNServices(string(out), DirectAppBundleID)
			if VPNServicesDown(svcs) {
				return nil
			}
			last = fmt.Sprintf("services %v", svcs)
			for _, svc := range svcs {
				if !svc.Down() && svc.ID != "" {
					if out, err := m.Run(ctx, "/usr/sbin/scutil", "--nc", "stop", svc.ID); err != nil {
						last = fmt.Sprintf("scutil --nc stop %s: %v: %s", svc.ID, err, bytes.TrimSpace(out))
					}
				}
			}
		}
		if !time.Now().Before(deadline) {
			return fmt.Errorf("%w: %s", ErrNativeStopUnverified, last)
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("%w: %v", ErrNativeStopUnverified, ctx.Err())
		case <-time.After(poll):
		}
	}
}

func (m *Migrator) abort(why string, tc TunnelControl) (int, error) {
	// Not the request's context: a client that goes away must not cut the
	// native stop check short.
	if err := m.rollback(context.Background(), why, tc); err != nil {
		return http.StatusInternalServerError, err
	}
	return http.StatusOK, nil
}

// commit verifies the takeover as root, independently of the app's word:
// the system extension is activated and enabled, the VPN configuration is
// connected, and the hub answers over the native tunnel (the daemon's own
// is down). All pass: committed, then the finish script. Any failure is an
// abort. A rollback in progress refuses the commit, before and after the
// checks.
func (m *Migrator) commit(ctx context.Context, tc TunnelControl) (int, error) {
	if s := m.State(); s.State != PhaseReleased || s.RollingBack || s.LeaseExpired(m.Now()) {
		return http.StatusConflict, fmt.Errorf("commit needs a live release, state is %s", s.State)
	}
	hub := ""
	if tc != nil {
		hub = tc.HubAddress()
	}
	if err := m.VerifyTakeover(ctx, hub); err != nil {
		_, _ = m.abort("commit check failed: "+err.Error(), tc)
		return http.StatusConflict, err
	}
	committed := false
	err := m.withState(func(s *MigrationState) (bool, error) {
		if s.State != PhaseReleased || s.RollingBack {
			return false, fmt.Errorf("state changed to %s during the checks", s.State)
		}
		s.LastError = ""
		s.To(PhaseCommitted, m.Now())
		committed = true
		return true, nil
	})
	if err != nil {
		return http.StatusConflict, err
	}
	if committed {
		m.stopLease()
		if err := m.startFinish(); err != nil {
			log.Printf("Migration: finish script: %v (retried at the next start)", err)
		}
	}
	return http.StatusOK, nil
}

// VerifyTakeover runs the commit checks. Output formats of these tools are
// not an API: a parse failure is a failure, never a pass.
func (m *Migrator) VerifyTakeover(ctx context.Context, hub string) error {
	out, err := m.Run(ctx, "/usr/bin/systemextensionsctl", "list")
	if err != nil {
		return fmt.Errorf("systemextensionsctl: %v", err)
	}
	if !SysexActivated(string(out), NativeTeamID, DirectTunnelBundleID) {
		return errors.New("the system extension is not activated and enabled")
	}
	out, err = m.Run(ctx, "/usr/sbin/scutil", "--nc", "list")
	if err != nil {
		return fmt.Errorf("scutil: %v", err)
	}
	if !VPNConnected(string(out), DirectAppBundleID) {
		return errors.New("the Wantastic VPN configuration is not connected")
	}
	if hub == "" {
		return errors.New("no hub address to check")
	}
	out, err = m.Run(ctx, "/sbin/ping", "-c", "3", "-i", "0.5", "-t", "8", "-q", hub)
	if err != nil || !strings.Contains(string(out), " 0.0% packet loss") {
		return fmt.Errorf("the hub %s does not answer over the native tunnel: %s", hub, bytes.TrimSpace(out))
	}
	return nil
}

// SysexActivated parses `systemextensionsctl list` for our extension in
// state [activated enabled].
func SysexActivated(out, team, bundleID string) bool {
	for _, line := range strings.Split(out, "\n") {
		f := strings.Split(line, "\t")
		if len(f) < 6 {
			continue
		}
		if strings.TrimSpace(f[2]) == team && strings.HasPrefix(strings.TrimSpace(f[3]), bundleID+" (") &&
			strings.TrimSpace(f[len(f)-1]) == "[activated enabled]" {
			return true
		}
	}
	return false
}

// VPNService is one line of `scutil --nc list`: the service ID and its
// status word (Connected, Disconnected, Connecting, ...; "" when the line
// could not be read).
type VPNService struct{ ID, Status string }

// Down reports Disconnected or Invalid; anything else, unreadable
// included, may carry traffic.
func (v VPNService) Down() bool { return v.Status == "Disconnected" || v.Status == "Invalid" }

// DirectVPNServices parses `scutil --nc list` for the VPN services of the
// app appBundleID, matched by the exact "[VPN:<id>]" suffix (so the store
// app's [VPN:app.wantastic.mac] never matches the direct ID).
func DirectVPNServices(out, appBundleID string) []VPNService {
	var svcs []VPNService
	for _, line := range strings.Split(out, "\n") {
		if !strings.HasSuffix(strings.TrimSpace(line), "[VPN:"+appBundleID+"]") {
			continue
		}
		svc := VPNService{}
		f := strings.Fields(line)
		for i, tok := range f {
			if len(tok) > 2 && strings.HasPrefix(tok, "(") && strings.HasSuffix(tok, ")") {
				svc.Status = strings.Trim(tok, "()")
				if i+1 < len(f) {
					svc.ID = f[i+1]
				}
				break
			}
		}
		svcs = append(svcs, svc)
	}
	return svcs
}

// VPNServicesDown reports every service down (none at all included).
func VPNServicesDown(svcs []VPNService) bool {
	for _, s := range svcs {
		if !s.Down() {
			return false
		}
	}
	return true
}

// VPNConnected parses `scutil --nc list` for a connected VPN service of the
// app appBundleID ("[VPN:<id>]" names the provider's app).
func VPNConnected(out, appBundleID string) bool {
	for _, line := range strings.Split(out, "\n") {
		if strings.Contains(line, "(Connected)") && strings.HasSuffix(strings.TrimSpace(line), "[VPN:"+appBundleID+"]") {
			return true
		}
	}
	return false
}

// startFinish writes the embedded finish script and starts it detached.
func (m *Migrator) startFinish() error {
	path := filepath.Join(m.migrationDir(), "migrate-finish.sh")
	if err := os.WriteFile(path, migrateFinishScript, 0o700); err != nil {
		return err
	}
	if err := os.MkdirAll(m.LogDir, 0o755); err != nil {
		return err
	}
	return m.StartDetached(path, []string{m.StateDir}, filepath.Join(m.LogDir, "migrate-finish.log"))
}

// ----------------------------------------------------------------------
// `wantasticd migrate --now`
// ----------------------------------------------------------------------

// MigrateNow starts a migration on this Mac without the rollout file (test
// Macs, support). Every other check still applies, and a build without the
// public key refuses. It runs the install step at once.
func (m *Migrator) MigrateNow(ctx context.Context, beta bool) (MigrationState, error) {
	if err := m.Enabled(); err != nil {
		return MigrationState{}, err
	}
	if beta {
		m.Channels = append(m.Channels[:len(m.Channels):len(m.Channels)], "beta")
	}
	err := m.withState(func(s *MigrationState) (bool, error) {
		switch s.State {
		case PhaseIdle, PhaseDeferred, PhaseWaitingUser, PhaseInstalled, PhaseReady:
		default:
			if !s.State.Blocked() {
				return false, fmt.Errorf("a migration is already at %s", s.State)
			}
		}
		s.Forced = true
		s.NextAttempt, s.TrashedAt, s.Failures = time.Time{}, time.Time{}, 0
		if s.State != PhaseIdle {
			s.WaitingSince, s.Prompts = time.Time{}, 0
			s.To(PhaseIdle, m.Now())
		}
		return true, nil
	})
	if err != nil {
		return m.State(), err
	}
	m.Step(ctx)
	s := m.State()
	if s.State == PhaseIdle && s.LastError != "" {
		return s, errors.New(s.LastError)
	}
	if s.State.Blocked() {
		return s, errors.New(s.LastError)
	}
	return s, nil
}

// ----------------------------------------------------------------------
// Production seams
// ----------------------------------------------------------------------

func runCommand(ctx context.Context, name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	return exec.CommandContext(ctx, name, args...).CombinedOutput()
}

// macOSVersion is the product version (kern.osproductversion).
func macOSVersion() string {
	v, err := syscall.Sysctl("kern.osproductversion")
	if err != nil {
		return ""
	}
	return strings.TrimSpace(v)
}

// consoleUser is the owner of /dev/console: the GUI user, or root at the
// login window (no user).
func consoleUser() (int, bool) {
	fi, err := os.Stat("/dev/console")
	if err != nil {
		return 0, false
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok || st.Uid == 0 {
		return 0, false
	}
	return int(st.Uid), true
}

// startDetached runs script in its own session with output to logPath, as
// the daemon's self-update does: launchd stopping the daemon must not stop
// it (the daemon plist has AbandonProcessGroup).
func startDetached(script string, args []string, logPath string) error {
	logFile, err := os.OpenFile(logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	defer logFile.Close()
	cmd := exec.Command("/bin/sh", append([]string{script}, args...)...)
	cmd.Stdout, cmd.Stderr = logFile, logFile
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	return cmd.Process.Release()
}

// chownTree gives the bundle to the console user and the admin group, what
// a Finder drag-install leaves, so Sparkle can update it without a password.
// It runs in the root-only staging directory, never follows symlinks, and
// refuses a regular file with more than one link: a hard link could be a
// root-owned file elsewhere on the volume.
func chownTree(root string, uid, gid int) error {
	return filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		fi, err := os.Lstat(path)
		if err != nil {
			return err
		}
		if st, ok := fi.Sys().(*syscall.Stat_t); ok && fi.Mode().IsRegular() && st.Nlink > 1 {
			return fmt.Errorf("%s has %d hard links: owner not changed", path, st.Nlink)
		}
		return os.Lchown(path, uid, gid)
	})
}
