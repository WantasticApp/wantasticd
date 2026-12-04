package update

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

var t0 = time.Date(2026, 12, 4, 10, 0, 0, 0, time.UTC)

func TestMigrationStateSaveLoad(t *testing.T) {
	dir := t.TempDir()
	path := StatePath(dir)
	s, err := LoadMigrationState(path)
	if err != nil || s.State != PhaseIdle {
		t.Fatalf("missing file: %+v %v", s, err)
	}
	s.To(PhaseCommitted, t0)
	s.AppVersion = "1.0.105"
	if err := SaveMigrationState(path, s); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	// POSIX modes only (the file is written on macOS; Windows reports 0666).
	if runtime.GOOS != "windows" && fi.Mode().Perm() != 0o644 {
		t.Fatalf("mode %v", fi.Mode())
	}
	data, _ := os.ReadFile(path)
	// migrate-finish.sh rewrites the phase with sed on this exact text.
	if !strings.HasPrefix(string(data), `{"state":"committed",`) {
		t.Fatalf("state is not first and compact: %s", data)
	}
	got, err := LoadMigrationState(path)
	if err != nil || got.State != PhaseCommitted || got.AppVersion != "1.0.105" || !got.Since.Equal(t0) {
		t.Fatalf("%+v %v", got, err)
	}
	if left, _ := filepath.Glob(filepath.Join(dir, "migration", ".state-*")); len(left) != 0 {
		t.Fatalf("temp files left: %v", left)
	}

	if err := os.WriteFile(path, []byte("{not json"), 0o644); err != nil {
		t.Fatal(err)
	}
	if s, err := LoadMigrationState(path); err == nil || s.State != PhaseIdle {
		t.Fatalf("corrupt file: %+v %v", s, err)
	}
}

func TestBackoff(t *testing.T) {
	var s MigrationState
	s.Fail(os.ErrNotExist, t0)
	if s.State != PhaseIdle || !s.NextAttempt.Equal(t0.Add(time.Hour)) || s.LastError == "" {
		t.Fatalf("%+v", s)
	}
	if !s.InBackoff(t0.Add(59*time.Minute)) || s.InBackoff(t0.Add(time.Hour)) {
		t.Fatal("1 h back-off")
	}
	s.Fail(os.ErrNotExist, t0)
	if !s.NextAttempt.Equal(t0.Add(4 * time.Hour)) {
		t.Fatalf("second back-off %v", s.NextAttempt.Sub(t0))
	}
	s.Fail(os.ErrNotExist, t0)
	s.Fail(os.ErrNotExist, t0)
	if !s.NextAttempt.Equal(t0.Add(24 * time.Hour)) {
		t.Fatalf("later back-off %v", s.NextAttempt.Sub(t0))
	}
}

func TestRepromptSchedule(t *testing.T) {
	var s MigrationState
	s.To(PhaseWaitingUser, t0)
	day := 24 * time.Hour
	var prompted []int
	for h := 0; h <= 20*24; h++ {
		now := t0.Add(time.Duration(h) * time.Hour)
		if s.RepromptDue(now) {
			s.Prompted(now)
			prompted = append(prompted, int(now.Sub(t0)/day))
		}
	}
	want := []int{0, 1, 3, 7, 14}
	if len(prompted) != len(want) {
		t.Fatalf("prompted on days %v, want %v", prompted, want)
	}
	for i := range want {
		if prompted[i] != want[i] {
			t.Fatalf("prompted on days %v, want %v", prompted, want)
		}
	}

	// A Mac that was off from day 0 to day 5 gets one prompt then, and the
	// next on day 7.
	var off MigrationState
	off.To(PhaseWaitingUser, t0)
	off.Prompted(t0)
	if !off.RepromptDue(t0.Add(5 * day)) {
		t.Fatal("no prompt after the Mac was off")
	}
	off.Prompted(t0.Add(5 * day))
	if off.RepromptDue(t0.Add(6 * day)) || !off.RepromptDue(t0.Add(7*day)) {
		t.Fatal("missed slots were not collapsed into one prompt")
	}
}

func TestDeferral(t *testing.T) {
	var s MigrationState
	s.To(PhaseWaitingUser, t0)
	if s.ShouldDefer(t0.Add(DeferAfter - time.Minute)) {
		t.Fatal("deferred early")
	}
	if !s.ShouldDefer(t0.Add(DeferAfter)) {
		t.Fatal("not deferred after 14 days")
	}
	s.To(PhaseDeferred, t0.Add(DeferAfter))
	if s.DeferredReminderDue(t0.Add(DeferAfter + 29*24*time.Hour)) {
		t.Fatal("reminder before 30 days")
	}
	if !s.DeferredReminderDue(t0.Add(DeferAfter + DeferredReminder)) {
		t.Fatal("no reminder after 30 days")
	}
}

func TestLeaseAndAbort(t *testing.T) {
	var s MigrationState
	s.To(PhaseReady, t0)
	if !s.ReleaseAllowed(t0) {
		t.Fatal("first release refused")
	}
	s.Release(t0)
	if s.State != PhaseReleased || !s.LeaseUntil.Equal(t0.Add(LeaseDuration)) || !s.State.HoldsTunnel() {
		t.Fatalf("%+v", s)
	}
	if s.LeaseExpired(t0.Add(LeaseDuration - time.Second)) || !s.LeaseExpired(t0.Add(LeaseDuration)) {
		t.Fatal("lease bounds")
	}
	if s.ReleaseAllowed(t0.Add(9 * time.Minute)) {
		t.Fatal("second release within 10 minutes allowed")
	}
	s.Abort("lease expired", t0.Add(LeaseDuration))
	if s.State != PhaseReady || s.Attempts != 1 || !s.LeaseUntil.IsZero() || s.State.HoldsTunnel() {
		t.Fatalf("after abort %+v", s)
	}
	s.Release(t0.Add(time.Hour))
	s.Abort("x", t0.Add(time.Hour))
	s.Release(t0.Add(2 * time.Hour))
	s.Abort("x", t0.Add(2*time.Hour))
	if s.State != PhaseWaitingUser || s.Attempts != 0 || !s.InBackoff(t0.Add(2*time.Hour)) {
		t.Fatalf("after 3 failed attempts %+v", s)
	}
}

func TestPhaseHolds(t *testing.T) {
	for _, p := range []MigrationPhase{PhaseIdle, PhaseDownloading, PhaseInstalled, PhaseWaitingUser, PhaseReady, PhaseDeferred, PhaseBlockedForeignApp} {
		if p.HoldsTunnel() {
			t.Errorf("%s holds the tunnel", p)
		}
	}
	for _, p := range []MigrationPhase{PhaseReleased, PhaseCommitted, PhaseDone} {
		if !p.HoldsTunnel() {
			t.Errorf("%s does not hold the tunnel", p)
		}
	}
}
