package update

// The migration state machine (docs/macos-native-migration.md 2.3), kept in
// <state dir>/migration/state.json. It lives on disk because the daemon
// restarts (self-updates, reboots) during a migration. Root-owned 0644 and
// without secrets, so the tray and the app can read it. Pure logic with an
// injected clock; the darwin migrator drives it.

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// MigrationPhase is the state machine's state.
type MigrationPhase string

const (
	PhaseIdle        MigrationPhase = "idle"
	PhaseDownloading MigrationPhase = "downloading"
	PhaseInstalled   MigrationPhase = "installed"
	PhaseWaitingUser MigrationPhase = "waiting_user"
	PhaseReady       MigrationPhase = "ready"
	PhaseReleased    MigrationPhase = "released"
	PhaseCommitted   MigrationPhase = "committed"
	PhaseDone        MigrationPhase = "done"
	PhaseDeferred    MigrationPhase = "deferred"

	PhaseBlockedForeignApp MigrationPhase = "blocked_foreign_app"
	PhaseBlockedNoGUIUser  MigrationPhase = "blocked_no_gui_user"
	PhaseBlockedOldMacOS   MigrationPhase = "blocked_macos_too_old"
)

// Blocked reports a blocked_* phase: the Mac stays on the daemon and the
// condition is re-checked.
func (p MigrationPhase) Blocked() bool {
	switch p {
	case PhaseBlockedForeignApp, PhaseBlockedNoGUIUser, PhaseBlockedOldMacOS:
		return true
	}
	return false
}

// Timings of the state machine (docs 2.4 and 2.6; owner decision D5).
const (
	// LeaseDuration is how long the daemon keeps its tunnel down after
	// release without a commit.
	LeaseDuration = 180 * time.Second
	// ReleaseInterval allows one release per this interval.
	ReleaseInterval = 10 * time.Minute
	// MaxHandoverAttempts failed releases before the window shows the error
	// and the state goes back to waiting_user with back-off.
	MaxHandoverAttempts = 3
	// DeferAfter without approval: deferred, no more automatic windows.
	DeferAfter = 14 * 24 * time.Hour
	// DeferredReminder is the passive reminder interval while deferred.
	DeferredReminder = 30 * 24 * time.Hour
	// TrashedRetryAfter: an app the user moved to the Trash is not
	// reinstalled for this long, then offered once more.
	TrashedRetryAfter = 30 * 24 * time.Hour
	// BlockedRecheck is how often a blocked_* state is re-checked, except
	// blocked_no_gui_user, which is retried on every (hourly) tick.
	BlockedRecheck = 24 * time.Hour
	// ReadyStale: a ready state without a release for this long (the app
	// quit, or a handover was aborted) goes back to waiting_user and its
	// reprompt schedule.
	ReadyStale = 15 * time.Minute
)

// repromptDays are the days (since waiting_user began) on which the app's
// migration window is reopened (docs 2.6).
var repromptDays = []int{0, 1, 3, 7, 14}

// MigrationState is state.json.
type MigrationState struct {
	State MigrationPhase `json:"state"`
	Since time.Time      `json:"since"`
	// AppVersion / AppBundleVersion are the installed app's versions.
	AppVersion       string `json:"app_version,omitempty"`
	AppBundleVersion string `json:"app_bundle_version,omitempty"`
	LastError        string `json:"last_error,omitempty"`
	// Failures counts consecutive download/verify/install failures; the
	// back-off grows with it (1 h, 4 h, 24 h).
	Failures    int       `json:"failures,omitempty"`
	NextAttempt time.Time `json:"next_attempt,omitempty"`
	// Attempts counts handover attempts (release without commit).
	Attempts     int       `json:"attempts,omitempty"`
	WaitingSince time.Time `json:"waiting_since,omitempty"`
	// Prompts is how many of repromptDays have been used.
	Prompts     int       `json:"prompts,omitempty"`
	LastPrompt  time.Time `json:"last_prompt,omitempty"`
	LastRelease time.Time `json:"last_release,omitempty"`
	LeaseUntil  time.Time `json:"lease_until,omitempty"`
	// Trashed: the user removed the installed app; Refusals counts it.
	TrashedAt time.Time `json:"trashed_at,omitempty"`
	Refusals  int       `json:"refusals,omitempty"`
	// Forced: started by `wantasticd migrate --now` (skips the rollout).
	Forced bool `json:"forced,omitempty"`
	// RollingBack: a released handover is being undone. The phase stays
	// released (the daemon's tunnel stays held) until the native tunnel is
	// confirmed down; only then is the state aborted and the daemon's
	// tunnel restored. The system extension refuses to start meanwhile.
	RollingBack bool `json:"rolling_back,omitempty"`
	// AlwaysOn: the daemon brought its tunnel up at boot (launchd RunAtLoad),
	// recorded at release. The app then turns on-demand on once the move is
	// done (docs 2.4 step 7.5).
	AlwaysOn bool `json:"always_on,omitempty"`
	// RolloutIssuedAt is the newest migration.json issued_at accepted: an
	// older (replayed) file is refused.
	RolloutIssuedAt time.Time `json:"rollout_issued_at,omitempty"`
}

// StatePath is state.json under the daemon's state directory.
func StatePath(stateDir string) string {
	return filepath.Join(stateDir, "migration", "state.json")
}

// LoadMigrationState reads state.json. A missing file is idle; an unreadable
// or corrupt one is returned as an error with an idle state, so callers can
// fail open (the tunnel guard) or start over (the migrator).
func LoadMigrationState(path string) (MigrationState, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return MigrationState{State: PhaseIdle}, nil
	}
	if err != nil {
		return MigrationState{State: PhaseIdle}, err
	}
	var s MigrationState
	if err := json.Unmarshal(data, &s); err != nil {
		return MigrationState{State: PhaseIdle}, fmt.Errorf("%s: %w", path, err)
	}
	if s.State == "" {
		s.State = PhaseIdle
	}
	return s, nil
}

// SaveMigrationState writes state.json atomically (temp file, fsync,
// rename), 0644 in a 0755 directory.
func SaveMigrationState(path string, s MigrationState) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	// Compact, with "state" first: migrate-finish.sh rewrites the phase with
	// sed after the daemon is gone.
	data, err := json.Marshal(s)
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".state-*.json")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.Write(append(data, '\n')); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmp.Name(), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

// To moves to phase p at now.
func (s *MigrationState) To(p MigrationPhase, now time.Time) {
	if s.State != p {
		s.Since = now
	}
	s.State = p
	if p == PhaseWaitingUser && s.WaitingSince.IsZero() {
		s.WaitingSince = now
	}
	if p != PhaseReleased {
		s.LeaseUntil = time.Time{}
		s.RollingBack = false
	}
}

// Fail records a failed download/verify/install: back to idle with back-off.
func (s *MigrationState) Fail(err error, now time.Time) {
	s.Failures++
	s.LastError = err.Error()
	s.NextAttempt = now.Add(Backoff(s.Failures))
	s.To(PhaseIdle, now)
}

// Backoff after n consecutive failures: 1 h, 4 h, then 24 h.
func Backoff(n int) time.Duration {
	switch {
	case n <= 1:
		return time.Hour
	case n == 2:
		return 4 * time.Hour
	default:
		return 24 * time.Hour
	}
}

// InBackoff reports a pending back-off.
func (s MigrationState) InBackoff(now time.Time) bool {
	return !s.NextAttempt.IsZero() && now.Before(s.NextAttempt)
}

// RepromptDue reports whether the migration window should be reopened now
// (waiting_user, days 0, 1, 3, 7 and 14). The caller records it with
// Prompted.
func (s MigrationState) RepromptDue(now time.Time) bool {
	if s.State != PhaseWaitingUser || s.WaitingSince.IsZero() || s.Prompts >= len(repromptDays) {
		return false
	}
	due := s.WaitingSince.Add(time.Duration(repromptDays[s.Prompts]) * 24 * time.Hour)
	return !now.Before(due)
}

// Prompted records one reprompt.
func (s *MigrationState) Prompted(now time.Time) {
	s.LastPrompt = now
	// Skip schedule slots that passed while the Mac was off: one prompt,
	// then the next future day.
	for s.Prompts < len(repromptDays) &&
		!now.Before(s.WaitingSince.Add(time.Duration(repromptDays[s.Prompts])*24*time.Hour)) {
		s.Prompts++
	}
}

// ShouldDefer reports that waiting_user has lasted DeferAfter.
func (s MigrationState) ShouldDefer(now time.Time) bool {
	return s.State == PhaseWaitingUser && !s.WaitingSince.IsZero() && now.Sub(s.WaitingSince) >= DeferAfter
}

// DeferredReminderDue reports the 30-day passive reminder while deferred.
func (s MigrationState) DeferredReminderDue(now time.Time) bool {
	if s.State != PhaseDeferred {
		return false
	}
	last := s.LastPrompt
	if last.IsZero() {
		last = s.Since
	}
	return now.Sub(last) >= DeferredReminder
}

// LeaseExpired reports a released state whose lease ran out.
func (s MigrationState) LeaseExpired(now time.Time) bool {
	return s.State == PhaseReleased && !s.LeaseUntil.IsZero() && !now.Before(s.LeaseUntil)
}

// ReleaseAllowed applies the one-release-per-ReleaseInterval limit.
func (s MigrationState) ReleaseAllowed(now time.Time) bool {
	return s.LastRelease.IsZero() || now.Sub(s.LastRelease) >= ReleaseInterval
}

// Release moves ready to released with a lease.
func (s *MigrationState) Release(now time.Time) {
	s.LastRelease = now
	s.To(PhaseReleased, now)
	s.RollingBack = false
	s.LeaseUntil = now.Add(LeaseDuration)
}

// Abort ends a handover without commit: back to ready, or to waiting_user
// with back-off after MaxHandoverAttempts.
func (s *MigrationState) Abort(why string, now time.Time) {
	s.Attempts++
	s.LastError = why
	if s.Attempts >= MaxHandoverAttempts {
		s.Attempts = 0
		s.NextAttempt = now.Add(Backoff(s.Failures + 1))
		s.To(PhaseWaitingUser, now)
		return
	}
	s.To(PhaseReady, now)
}

// HoldsTunnel reports the phases in which the daemon's tunnel must stay
// down: released (the native tunnel is starting), committed and done (the
// native app owns the device). Whether done still holds also depends on
// the direct app being installed (the caller checks).
func (p MigrationPhase) HoldsTunnel() bool {
	return p == PhaseReleased || p == PhaseCommitted || p == PhaseDone
}
