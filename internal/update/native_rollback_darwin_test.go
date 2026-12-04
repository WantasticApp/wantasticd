//go:build darwin

package update

import (
	"context"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// Rollback order (one WireGuard key, one live tunnel): every path that
// brings the daemon's tunnel back must first stop the direct app's VPN
// service and see it Disconnected, and must have saved the aborted state.

// orderTunnel is a TunnelControl that records, at each RestoreTunnel, what
// the fake scutil reports and what state.json says at that moment.
type orderTunnel struct {
	fakeTunnel
	h        *harness
	mu       sync.Mutex
	atRestor []string
}

func (o *orderTunnel) RestoreTunnel() error {
	o.h.tools.mu.Lock()
	vpn := o.h.tools.out["scutil"]
	o.h.tools.mu.Unlock()
	s := o.h.m.State()
	o.mu.Lock()
	o.atRestor = append(o.atRestor, string(s.State)+" "+map[bool]string{true: "vpn-down", false: "vpn-up"}[VPNServicesDown(DirectVPNServices(vpn, DirectAppBundleID))])
	o.mu.Unlock()
	return o.fakeTunnel.RestoreTunnel()
}

func (o *orderTunnel) restoresSeen() []string {
	o.mu.Lock()
	defer o.mu.Unlock()
	return append([]string(nil), o.atRestor...)
}

func newOrderHarness(t *testing.T) (*harness, *orderTunnel) {
	h := newHarness(t)
	o := &orderTunnel{fakeTunnel: fakeTunnel{hub: "10.6.81.33"}, h: h}
	return h, o
}

func (h *harness) apiWith(t *testing.T, tc TunnelControl, op, token string) int {
	t.Helper()
	r, _ := http.NewRequest(http.MethodPost, "/api/migration/"+op, nil)
	r.Header.Set(MigrationTokenHeader, token)
	w := &recorder{header: http.Header{}}
	h.m.ServeMigration(w, r, tc)
	return w.code
}

type recorder struct {
	header http.Header
	code   int
}

func (r *recorder) Header() http.Header         { return r.header }
func (r *recorder) Write(b []byte) (int, error) { return len(b), nil }
func (r *recorder) WriteHeader(code int)        { r.code = code }

// released brings a fresh harness to released with the native tunnel up.
func released(t *testing.T, h *harness, tc TunnelControl) string {
	t.Helper()
	h.install(t)
	tok := h.token(t)
	if c := h.apiWith(t, tc, "ready", tok); c != http.StatusOK {
		t.Fatalf("ready %d", c)
	}
	if c := h.apiWith(t, tc, "release", tok); c != http.StatusOK {
		t.Fatalf("release %d", c)
	}
	h.m.stopLease()
	return tok
}

func TestRollbackStopsNativeBeforeRestore(t *testing.T) {
	paths := map[string]func(t *testing.T, h *harness, o *orderTunnel, tok string){
		"abort": func(t *testing.T, h *harness, o *orderTunnel, tok string) {
			if c := h.apiWith(t, o, "abort", tok); c != http.StatusOK {
				t.Fatalf("abort %d", c)
			}
		},
		"lease timer": func(t *testing.T, h *harness, o *orderTunnel, tok string) {
			h.advance(LeaseDuration)
			h.m.leaseCheck()
		},
		"hourly tick": func(t *testing.T, h *harness, o *orderTunnel, tok string) {
			h.advance(LeaseDuration + time.Hour)
			h.m.Step(context.Background())
		},
		"failed commit": func(t *testing.T, h *harness, o *orderTunnel, tok string) {
			h.tools.mu.Lock()
			h.tools.out["ping"] = "3 packets transmitted, 0 packets received, 100.0% packet loss\n"
			h.tools.mu.Unlock()
			if c := h.apiWith(t, o, "commit", tok); c != http.StatusConflict {
				t.Fatalf("commit %d", c)
			}
		},
	}
	for name, run := range paths {
		t.Run(name, func(t *testing.T) {
			h, o := newOrderHarness(t)
			tok := released(t, h, o)
			run(t, h, o, tok)
			if got := o.restoresSeen(); len(got) != 1 || got[0] != "ready vpn-down" {
				t.Fatalf("restore saw %v (want the aborted state and the native VPN down)\ncalls %v", got, h.tools.calls)
			}
			if h.tools.called("scutil --nc stop 40BB6DDC-E7F0-472E-9744-DA1A9BD56B70") != 1 {
				t.Fatalf("native VPN not stopped: %v", h.tools.calls)
			}
		})
	}
}

func TestRollbackFailedReleaseSavesAbortBeforeRestore(t *testing.T) {
	h, o := newOrderHarness(t)
	h.install(t)
	tok := h.token(t)
	h.apiWith(t, o, "ready", tok)
	o.releaseErr = errors.New("device busy")
	if c := h.apiWith(t, o, "release", tok); c != http.StatusInternalServerError {
		t.Fatalf("release %d", c)
	}
	if got := o.restoresSeen(); len(got) != 1 || !strings.HasPrefix(got[0], "ready ") {
		t.Fatalf("restore saw %v", got)
	}
}

func TestRollbackWaitsForANativeTunnelThatWillNotStop(t *testing.T) {
	h, o := newOrderHarness(t)
	tok := released(t, h, o)
	h.tools.mu.Lock()
	h.tools.stopIgnored = true
	h.tools.mu.Unlock()

	if c := h.apiWith(t, o, "abort", tok); c != http.StatusInternalServerError {
		t.Fatalf("abort %d", c)
	}
	h.m.stopLease()
	if got := o.restoresSeen(); len(got) != 0 {
		t.Fatalf("daemon tunnel restored while the native one may run: %v", got)
	}
	s := h.m.State()
	if s.State != PhaseReleased || !s.RollingBack {
		t.Fatalf("state %+v", s)
	}
	// The daemon's tunnel stays held, and the app cannot commit now.
	if err := h.m.TunnelHold(); !errors.Is(err, ErrTunnelHeld) {
		t.Fatalf("hold %v", err)
	}
	if c := h.apiWith(t, o, "commit", tok); c != http.StatusConflict {
		t.Fatalf("commit during a rollback: %d", c)
	}
	if h.m.State().State != PhaseReleased {
		t.Fatal("commit changed a rolling-back state")
	}

	// The retry (the timer, or the hourly tick) finishes the rollback once
	// the native tunnel goes down.
	h.tools.mu.Lock()
	h.tools.stopIgnored = false
	h.tools.mu.Unlock()
	h.m.leaseCheck()
	if got := o.restoresSeen(); len(got) != 1 || got[0] != "ready vpn-down" {
		t.Fatalf("restore saw %v", got)
	}
}

func TestRollbackNeverStopsTheStoreApp(t *testing.T) {
	h, o := newOrderHarness(t)
	store := "* (Connected)      STORE-0000 VPN (app.wantastic.mac.tunnel) \"Wantastic\"     [VPN:app.wantastic.mac]\n"
	h.tools.out["scutil"] += store
	tok := released(t, h, o)
	if c := h.apiWith(t, o, "abort", tok); c != http.StatusOK {
		t.Fatalf("abort %d", c)
	}
	if h.tools.called("scutil --nc stop STORE-0000") != 0 {
		t.Fatalf("stopped the store app's VPN: %v", h.tools.calls)
	}
	if !strings.Contains(h.tools.out["scutil"], "(Connected)      STORE-0000") {
		t.Fatal("store VPN changed")
	}
	if len(o.restoresSeen()) != 1 {
		t.Fatal("not restored")
	}
}

func TestDirectVPNServices(t *testing.T) {
	out := "Available network connection services in the current set (*=enabled):\n" +
		"* (Disconnected)   F601 VPN (com.wireguard.macos) \"the park\"   [VPN:com.wireguard.macos]\n" +
		"* (Connected)      40BB VPN (app.wantastic.mac) \"Wantastic\"    [VPN:app.wantastic.mac]\n" +
		"* (Connecting)     77AA VPN (app.wantastic.mac.direct.tunnel) \"Wantastic\" [VPN:app.wantastic.mac.direct]\n" +
		"  (Invalid)        88BB VPN (app.wantastic.mac.direct.tunnel) \"Old\"       [VPN:app.wantastic.mac.direct]\n"
	got := DirectVPNServices(out, DirectAppBundleID)
	if len(got) != 2 || got[0] != (VPNService{"77AA", "Connecting"}) || got[1] != (VPNService{"88BB", "Invalid"}) {
		t.Fatalf("%+v", got)
	}
	if VPNServicesDown(got) {
		t.Fatal("connecting counted as down")
	}
	if !VPNServicesDown(nil) {
		t.Fatal("no service is down")
	}
	if VPNServicesDown(DirectVPNServices("* garbage [VPN:app.wantastic.mac.direct]\n", DirectAppBundleID)) {
		t.Fatal("unreadable line counted as down")
	}
}

func TestReleaseRecordsAlwaysOn(t *testing.T) {
	h := newHarness(t)
	plist := filepath.Join(t.TempDir(), "com.wantastic.wantasticd.plist")
	os.WriteFile(plist, []byte(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>com.wantastic.wantasticd</string><key>RunAtLoad</key><true/></dict></plist>`), 0o644)
	h.m.DaemonPlist = plist
	released(t, h, h.tunnel)
	if s := h.m.State(); !s.AlwaysOn {
		t.Fatalf("always_on not recorded: %+v", s)
	}
	h2 := newHarness(t)
	released(t, h2, h2.tunnel)
	if h2.m.State().AlwaysOn {
		t.Fatal("always_on without a daemon plist")
	}
}

func TestChownTreeRefusesHardLinks(t *testing.T) {
	dir := t.TempDir()
	app := filepath.Join(dir, "Wantastic.app")
	os.MkdirAll(filepath.Join(app, "Contents"), 0o755)
	os.WriteFile(filepath.Join(app, "Contents", "Info.plist"), []byte("x"), 0o644)
	if err := chownTree(app, os.Getuid(), os.Getgid()); err != nil {
		t.Fatalf("plain tree: %v", err)
	}
	outside := filepath.Join(dir, "root-owned-elsewhere")
	os.WriteFile(outside, []byte("y"), 0o644)
	if err := os.Link(outside, filepath.Join(app, "Contents", "link")); err != nil {
		t.Fatal(err)
	}
	if err := chownTree(app, os.Getuid(), os.Getgid()); err == nil || !strings.Contains(err.Error(), "hard links") {
		t.Fatalf("hard link chowned: %v", err)
	}
}

func TestStagingRefusesAWritableStateDirectory(t *testing.T) {
	h := newHarness(t)
	os.MkdirAll(filepath.Join(h.state, "migration"), 0o755)
	os.Chmod(filepath.Join(h.state, "migration"), 0o777)
	if _, err := h.m.makeStaging(); err == nil {
		t.Fatal("staged in a world-writable directory")
	}
	os.Chmod(filepath.Join(h.state, "migration"), 0o755)
	dir, err := h.m.makeStaging()
	if err != nil {
		t.Fatal(err)
	}
	if fi, _ := os.Stat(dir); fi.Mode().Perm() != 0o700 {
		t.Fatalf("staging mode %v", fi.Mode().Perm())
	}
}

// The installed app is used as it is only when it verifies completely; one
// that does not is replaced by a verified download.
func TestInstalledAppMustVerify(t *testing.T) {
	failInstalled := func(h *harness) {
		base := h.tools.run
		h.m.Run = func(ctx context.Context, name string, args ...string) ([]byte, error) {
			if filepath.Base(name) == "codesign" && strings.HasPrefix(args[len(args)-1], h.apps) {
				return []byte("invalid signature"), fakeExit{1}
			}
			return base(ctx, name, args...)
		}
	}
	t.Run("verified at the appcast version: no download", func(t *testing.T) {
		h := newHarness(t)
		writeBundle(t, h.apps, DirectAppBundleID, "1.0.105", "100010599", "14.0")
		h.install(t)
		if h.hit("/v1.0.105/Wantastic-macos-1.0.105.zip") != 0 {
			t.Fatal("downloaded over a verified app")
		}
		if h.tools.called("codesign --verify --deep --strict "+filepath.Join(h.apps, "Wantastic.app")) == 0 {
			t.Fatalf("installed app not verified: %v", h.tools.calls)
		}
	})
	t.Run("plist says direct but the signature fails: replaced", func(t *testing.T) {
		h := newHarness(t)
		writeBundle(t, h.apps, DirectAppBundleID, "1.0.105", "100010599", "14.0")
		failInstalled(h)
		h.install(t)
		if h.hit("/v1.0.105/Wantastic-macos-1.0.105.zip") != 1 {
			t.Fatal("unverified installed app trusted")
		}
	})
	t.Run("not notarized: replaced", func(t *testing.T) {
		h := newHarness(t)
		writeBundle(t, h.apps, DirectAppBundleID, "1.0.105", "100010599", "14.0")
		base := h.tools.run
		h.m.Run = func(ctx context.Context, name string, args ...string) ([]byte, error) {
			if filepath.Base(name) == "spctl" && strings.HasPrefix(args[len(args)-1], h.apps) {
				return []byte("rejected"), fakeExit{3}
			}
			return base(ctx, name, args...)
		}
		h.install(t)
		if h.hit("/v1.0.105/Wantastic-macos-1.0.105.zip") != 1 {
			t.Fatal("unnotarized installed app trusted")
		}
	})
}

func TestReadyIsNotADeadEnd(t *testing.T) {
	h := newHarness(t)
	h.install(t)
	tok := h.token(t)
	if c := h.apiWith(t, h.tunnel, "ready", tok); c != http.StatusOK {
		t.Fatal(c)
	}
	opens := func() int { return h.tools.called("launchctl asuser 501") }
	before := opens()
	h.advance(ReadyStale - time.Minute)
	h.m.Step(context.Background())
	if s := h.m.State(); s.State != PhaseReady {
		t.Fatalf("ready left early: %s", s.State)
	}
	h.advance(24 * time.Hour)
	h.m.Step(context.Background())
	if s := h.m.State(); s.State != PhaseWaitingUser || opens() != before+1 {
		t.Fatalf("stale ready: %+v opens %d", s, opens()-before)
	}
	// migrate --now also restarts from ready.
	h2 := newHarness(t)
	h2.install(t)
	h2.apiWith(t, h2.tunnel, "ready", h2.token(t))
	if _, err := h2.m.MigrateNow(context.Background(), false); err != nil {
		t.Fatalf("migrate --now from ready: %v", err)
	}
}

func TestRolloutFreshness(t *testing.T) {
	now := t0
	r := Rollout{Enabled: true, Percent: 100, IssuedAt: now.Add(-time.Hour)}
	if err := r.Fresh(now, time.Time{}); err != nil {
		t.Fatal(err)
	}
	for name, c := range map[string]struct {
		issued, floor time.Time
	}{
		"no issued_at":     {time.Time{}, time.Time{}},
		"stale":            {now.Add(-RolloutMaxAge - time.Hour), time.Time{}},
		"future":           {now.Add(2 * rolloutClockSkew), time.Time{}},
		"older than floor": {now.Add(-2 * time.Hour), now.Add(-time.Hour)},
	} {
		r.IssuedAt = c.issued
		if err := r.Fresh(now, c.floor); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	// The same file fetched again (issued_at == floor) is fine.
	r.IssuedAt = now.Add(-time.Hour)
	if err := r.Fresh(now, r.IssuedAt); err != nil {
		t.Fatal(err)
	}
}

func TestRolloutReplayCannotUndoTheKillSwitch(t *testing.T) {
	h := newHarness(t)
	sign := func(enabled bool, issued time.Time) {
		file, err := SignRollout(Rollout{Enabled: enabled, Percent: 100, IssuedAt: issued}, h.priv)
		if err != nil {
			t.Fatal(err)
		}
		h.mu.Lock()
		h.rollout = file
		h.mu.Unlock()
	}
	old := h.m.Now().Add(-48 * time.Hour)
	sign(false, h.m.Now().Add(-time.Hour)) // the kill switch
	if h.m.Step(context.Background()) {
		t.Fatal("migrated with the switch off")
	}
	if s := h.m.State(); !s.RolloutIssuedAt.Equal(h.m.Now().Add(-time.Hour)) {
		t.Fatalf("floor not saved with the switch off: %+v", s)
	}
	sign(true, old) // a replayed, older enabled:true
	if h.m.Step(context.Background()) || h.hit("/mac/appcast.xml") != 0 {
		t.Fatal("replayed rollout file accepted")
	}
	// A stale file is off too.
	h2 := newHarness(t)
	file, _ := SignRollout(Rollout{Enabled: true, Percent: 100, IssuedAt: h2.m.Now().Add(-RolloutMaxAge - time.Hour)}, h2.priv)
	h2.rollout = file
	if h2.m.Step(context.Background()) || h2.hit("/mac/appcast.xml") != 0 {
		t.Fatal("stale rollout file accepted")
	}
}
