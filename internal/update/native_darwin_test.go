//go:build darwin

package update

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// Tests of the darwin migrator against temp directories, a TLS test server
// for get.wantastic.app and fake codesign/spctl/launchctl/systemextensionsctl/
// scutil/ping. plutil and ditto are the real tools (read-only or confined to
// the temp directories). Nothing here touches /Applications, launchd or the
// installed daemon.

type fakeExit struct{ code int }

func (e fakeExit) Error() string { return fmt.Sprintf("exit status %d", e.code) }
func (e fakeExit) ExitCode() int { return e.code }

type fakeTools struct {
	mu    sync.Mutex
	calls []string
	// reply overrides by tool base name: output and exit code.
	out  map[string]string
	code map[string]int
	// stopIgnored: `scutil --nc stop` has no effect (a native tunnel that
	// will not go down). Otherwise it turns the fake's Connected services
	// of the stopped ID Disconnected.
	stopIgnored bool
}

func (f *fakeTools) run(ctx context.Context, name string, args ...string) ([]byte, error) {
	f.mu.Lock()
	f.calls = append(f.calls, filepath.Base(name)+" "+strings.Join(args, " "))
	base := filepath.Base(name)
	if base == "scutil" && len(args) == 3 && args[1] == "stop" && !f.stopIgnored {
		var lines []string
		for _, line := range strings.Split(f.out["scutil"], "\n") {
			if strings.Contains(line, " "+args[2]+" ") {
				line = strings.Replace(line, "(Connected)", "(Disconnected)", 1)
			}
			lines = append(lines, line)
		}
		f.out["scutil"] = strings.Join(lines, "\n")
	}
	out, code := f.out[base], f.code[base]
	f.mu.Unlock()
	switch base {
	case "plutil", "ditto":
		return exec.CommandContext(ctx, name, args...).CombinedOutput()
	}
	if code != 0 {
		return []byte(out), fakeExit{code}
	}
	return []byte(out), nil
}

func (f *fakeTools) called(prefix string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := 0
	for _, c := range f.calls {
		if strings.HasPrefix(c, prefix) {
			n++
		}
	}
	return n
}

type fakeTunnel struct {
	mu                sync.Mutex
	released, restore int
	hub               string
	releaseErr        error
}

func (f *fakeTunnel) ReleaseTunnel() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.released++
	return f.releaseErr
}
func (f *fakeTunnel) RestoreTunnel() error { f.mu.Lock(); f.restore++; f.mu.Unlock(); return nil }
func (f *fakeTunnel) HubAddress() string   { return f.hub }
func (f *fakeTunnel) restores() int        { f.mu.Lock(); defer f.mu.Unlock(); return f.restore }

type harness struct {
	m        *Migrator
	tools    *fakeTools
	tunnel   *fakeTunnel
	srv      *httptest.Server
	priv     ed25519.PrivateKey
	apps     string
	state    string
	now      time.Time
	rollout  []byte // nil: 404
	appcast  []byte
	archive  []byte
	hits     map[string]int
	finished []string
	chowned  []string
	console  bool
	mu       sync.Mutex
}

const fakeMachineID = "11111111-2222-3333-4444-555555555555"

func newHarness(t *testing.T) *harness {
	t.Helper()
	pub, priv := testKey(t, 9)
	h := &harness{
		tools: &fakeTools{out: map[string]string{
			"spctl":               "x: accepted\nsource=Notarized Developer ID\norigin=Developer ID Application: Wantastic LLC (7R6PNABZ7H)\n",
			"systemextensionsctl": "1 extension(s)\n--- com.apple.system_extension.network_extension\nenabled\tactive\tteamID\tbundleID (version)\tname\t[state]\n*\t*\t7R6PNABZ7H\tapp.wantastic.mac.direct.tunnel (1.0.105/100010599)\tWantastic Tunnel\t[activated enabled]\n",
			"scutil":              "Available network connection services in the current set (*=enabled):\n* (Connected)      40BB6DDC-E7F0-472E-9744-DA1A9BD56B70 VPN (app.wantastic.mac.direct) \"Wantastic\"     [VPN:app.wantastic.mac.direct]\n",
			"ping":                "3 packets transmitted, 3 packets received, 0.0% packet loss\n",
		}, code: map[string]int{}},
		tunnel:  &fakeTunnel{hub: "10.6.81.33"},
		priv:    priv,
		apps:    t.TempDir(),
		state:   t.TempDir(),
		now:     t0,
		hits:    map[string]int{},
		console: true,
	}
	h.srv = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h.mu.Lock()
		h.hits[r.URL.Path]++
		var body []byte
		switch r.URL.Path {
		case "/mac/migration.json":
			body = h.rollout
		case "/mac/appcast.xml":
			body = h.appcast
		case "/v1.0.105/Wantastic-macos-1.0.105.zip":
			body = h.archive
		}
		h.mu.Unlock()
		if body == nil {
			http.NotFound(w, r)
			return
		}
		w.Write(body)
	}))
	t.Cleanup(h.srv.Close)
	h.m = &Migrator{
		StateDir:        h.state,
		ApplicationsDir: h.apps,
		LogDir:          filepath.Join(h.state, "logs"),
		BaseURL:         h.srv.URL,
		HTTP:            h.srv.Client(),
		PublicKey:       pub,
		Run:             h.tools.run,
		Now:             func() time.Time { h.mu.Lock(); defer h.mu.Unlock(); return h.now },
		MacOSVersion:    func() string { return "15.2" },
		ConsoleUser: func() (int, bool) {
			h.mu.Lock()
			defer h.mu.Unlock()
			return 501, h.console
		},
		MachineID:      func() (string, error) { return fakeMachineID, nil },
		HashedDeviceID: func() (string, error) { return "00000005abcdef", nil }, // bucket 5
		StartDetached: func(script string, args []string, logPath string) error {
			h.mu.Lock()
			h.finished = append(h.finished, script)
			h.mu.Unlock()
			return nil
		},
		Chown: func(path string, uid, gid int) error {
			h.mu.Lock()
			h.chowned = append(h.chowned, fmt.Sprintf("%s %d:%d", filepath.Base(path), uid, gid))
			h.mu.Unlock()
			return nil
		},
		RequireNotarization: true,
		Requirement:         DeveloperIDRequirement,
		NativeStopWait:      200 * time.Millisecond,
		NativePoll:          5 * time.Millisecond,
		RetryAfter:          time.Hour, // tests drive retries themselves
	}
	h.publish(t, "1.0.105", "100010599", "14.0")
	return h
}

func (h *harness) advance(d time.Duration) { h.mu.Lock(); h.now = h.now.Add(d); h.mu.Unlock() }

// writeBundle makes a minimal app bundle with the system extension inside.
func writeBundle(t *testing.T, dir, id, short, build, minOS string) string {
	t.Helper()
	app := filepath.Join(dir, "Wantastic.app")
	plist := func(path, id, exe string) {
		if err := os.MkdirAll(filepath.Join(path, "Contents", "MacOS"), 0o755); err != nil {
			t.Fatal(err)
		}
		body := `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>` + id + `</string>
<key>CFBundleExecutable</key><string>` + exe + `</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>` + short + `</string>
<key>CFBundleVersion</key><string>` + build + `</string>
<key>LSMinimumSystemVersion</key><string>` + minOS + `</string>
</dict></plist>
`
		if err := os.WriteFile(filepath.Join(path, "Contents", "Info.plist"), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
		bin, err := os.ReadFile("/usr/bin/true")
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(path, "Contents", "MacOS", exe), bin, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	plist(app, id, "Wantastic")
	plist(filepath.Join(app, sysexRelPath), DirectTunnelBundleID, DirectTunnelBundleID)
	return app
}

// publish builds the archive with the real ditto, signs it and the appcast.
func (h *harness) publish(t *testing.T, short, build, minOS string) {
	t.Helper()
	src := t.TempDir()
	app := writeBundle(t, src, DirectAppBundleID, short, build, minOS)
	zip := filepath.Join(t.TempDir(), "a.zip")
	if out, err := exec.Command("/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, zip).CombinedOutput(); err != nil {
		t.Fatalf("ditto: %v %s", err, out)
	}
	data, err := os.ReadFile(zip)
	if err != nil {
		t.Fatal(err)
	}
	sig := base64.StdEncoding.EncodeToString(ed25519.Sign(h.priv, data))
	content := appcastXML(itemXML(short, build, minOS, "", h.srv.URL+"/v1.0.105/Wantastic-macos-1.0.105.zip", sig, int64(len(data))))
	h.mu.Lock()
	h.archive = data
	h.appcast = SignFeed(content, h.priv)
	h.mu.Unlock()
}

func (h *harness) enableRollout(t *testing.T, percent int) {
	t.Helper()
	file, err := SignRollout(Rollout{Enabled: true, Percent: percent, IssuedAt: h.m.Now()}, h.priv)
	if err != nil {
		t.Fatal(err)
	}
	h.mu.Lock()
	h.rollout = file
	h.mu.Unlock()
}

func (h *harness) hit(path string) int { h.mu.Lock(); defer h.mu.Unlock(); return h.hits[path] }

func (h *harness) api(t *testing.T, op, token string, origin bool) *httptest.ResponseRecorder {
	t.Helper()
	r := httptest.NewRequest(http.MethodPost, "/api/migration/"+op, nil)
	if token != "" {
		r.Header.Set(MigrationTokenHeader, token)
	}
	if origin {
		r.Header.Set("Origin", "https://evil.example")
	}
	w := httptest.NewRecorder()
	h.m.ServeMigration(w, r, h.tunnel)
	return w
}

func (h *harness) token(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(h.state, "migration", "token"))
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(b))
}

func installedID(t *testing.T, app string) string {
	t.Helper()
	out, err := exec.Command("/usr/bin/plutil", "-extract", "CFBundleIdentifier", "raw", "-o", "-", filepath.Join(app, "Contents", "Info.plist")).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

// install runs the migration up to waiting_user.
func (h *harness) install(t *testing.T) {
	t.Helper()
	h.enableRollout(t, 10)
	if !h.m.Step(context.Background()) {
		t.Fatalf("step did no work: %+v", h.m.State())
	}
	if s := h.m.State(); s.State != PhaseWaitingUser {
		t.Fatalf("state %+v", s)
	}
}

func TestMigrationOffWithoutPublicKey(t *testing.T) {
	h := newHarness(t)
	h.enableRollout(t, 100)
	h.m.PublicKey = nil
	if h.m.Step(context.Background()) {
		t.Fatal("step worked without a key")
	}
	if _, err := h.m.MigrateNow(context.Background(), false); !errors.Is(err, ErrNoPublicKey) {
		t.Fatalf("migrate --now without a key: %v", err)
	}
	if w := h.api(t, "ready", "x", false); w.Code != http.StatusNotFound {
		t.Fatalf("api without a key: %d", w.Code)
	}
	if h.hit("/mac/migration.json")+h.hit("/mac/appcast.xml") != 0 {
		t.Fatal("network used without a key")
	}
	// The shipped migrator has no key either.
	if NativeAppPublicEDKey == "" && NewMigrator(t.TempDir()).Enabled() == nil {
		t.Fatal("production migrator enabled without a key")
	}
}

func TestMigrationOffWithoutRolloutFile(t *testing.T) {
	h := newHarness(t)
	if h.m.Step(context.Background()) {
		t.Fatal("step worked without migration.json")
	}
	if h.hit("/mac/migration.json") != 1 || h.hit("/mac/appcast.xml") != 0 {
		t.Fatalf("hits %v", h.hits)
	}
	if s := h.m.State(); s.State != PhaseIdle {
		t.Fatalf("state %s", s.State)
	}
	if _, err := os.Stat(filepath.Join(h.apps, "Wantastic.app")); err == nil {
		t.Fatal("installed without a rollout")
	}
	// A rollout that excludes this device's bucket (5) is off too, and so is
	// a file signed with another key.
	h.enableRollout(t, 5)
	if h.m.Step(context.Background()) || h.hit("/mac/appcast.xml") != 0 {
		t.Fatal("excluded bucket migrated")
	}
	_, other := testKey(t, 42)
	bad, _ := SignRollout(Rollout{Enabled: true, Percent: 100}, other)
	h.mu.Lock()
	h.rollout = bad
	h.mu.Unlock()
	if h.m.Step(context.Background()) || h.hit("/mac/appcast.xml") != 0 {
		t.Fatal("rollout signed with another key migrated")
	}
	// The kill switch.
	off, _ := SignRollout(Rollout{Enabled: false, Percent: 100}, h.priv)
	h.mu.Lock()
	h.rollout = off
	h.mu.Unlock()
	if h.m.Step(context.Background()) || h.hit("/mac/appcast.xml") != 0 {
		t.Fatal("disabled rollout migrated")
	}
}

func TestMigrationInstall(t *testing.T) {
	h := newHarness(t)
	// A staging directory left by a killed run is cleaned up.
	if err := os.MkdirAll(filepath.Join(h.state, "migration", "staging-old"), 0o700); err != nil {
		t.Fatal(err)
	}
	h.install(t)
	// Staged and verified in the root-only state directory, never in
	// /Applications.
	if h.tools.called("ditto -x -k "+filepath.Join(h.state, "migration", "download", "Wantastic.zip")+" "+filepath.Join(h.state, "migration", "staging-")) != 1 {
		t.Fatalf("not unpacked into the state directory: %v", h.tools.calls)
	}
	if h.tools.called("codesign --verify --deep --strict "+filepath.Join(h.state, "migration", "staging-")) != 2 {
		t.Fatalf("not verified in the state directory: %v", h.tools.calls)
	}
	if left, _ := filepath.Glob(filepath.Join(h.state, "migration", "staging-*")); len(left) != 0 {
		t.Fatalf("staging left: %v", left)
	}
	if left, _ := os.ReadDir(h.apps); len(left) != 1 {
		t.Fatalf("/Applications holds more than the app: %v", left)
	}

	app := filepath.Join(h.apps, "Wantastic.app")
	if id := installedID(t, app); id != DirectAppBundleID {
		t.Fatalf("installed %q", id)
	}
	if _, err := os.Stat(filepath.Join(h.state, "migration", "download")); !os.IsNotExist(err) {
		t.Fatalf("download dir left: %v", err)
	}
	// The device ID seed (section 0) and the token.
	id, err := os.ReadFile(filepath.Join(h.state, ".device-id"))
	if err != nil || strings.TrimSpace(string(id)) != fakeMachineID {
		t.Fatalf(".device-id %q %v", id, err)
	}
	fi, err := os.Stat(filepath.Join(h.state, "migration", "token"))
	if err != nil || fi.Mode().Perm() != 0o600 || len(h.token(t)) != 64 {
		t.Fatalf("token %v %v", fi, err)
	}
	// Owned by the console user and admin, checked before the rename.
	if len(h.chowned) != 1 || h.chowned[0] != "Wantastic.app 501:80" {
		t.Fatalf("chown %v", h.chowned)
	}
	for _, want := range []string{
		"codesign --verify --deep --strict " + filepath.Join(h.state, "migration", "staging-"),
		"codesign --verify -R =anchor apple generic and identifier \"app.wantastic.mac.direct\" and certificate leaf[subject.OU] = \"7R6PNABZ7H\"",
		"codesign --verify -R =anchor apple generic and identifier \"app.wantastic.mac.direct.tunnel\"",
		"spctl --assess --type execute -vv",
		"launchctl asuser 501 /usr/bin/open -b app.wantastic.mac.direct --args --migrate",
	} {
		if h.tools.called(want) == 0 {
			t.Errorf("not called: %s\ncalls: %v", want, h.tools.calls)
		}
	}
	s := h.m.State()
	if s.AppVersion != "1.0.105" || s.AppBundleVersion != "100010599" || s.Prompts != 1 {
		t.Fatalf("%+v", s)
	}
	// Nothing holds the daemon's tunnel before the release.
	if err := h.m.TunnelHold(); err != nil {
		t.Fatalf("hold while waiting: %v", err)
	}
}

func TestMigrationExistingDeviceIDKept(t *testing.T) {
	h := newHarness(t)
	if err := os.WriteFile(filepath.Join(h.state, ".device-id"), []byte("keep-me\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	h.install(t)
	if b, _ := os.ReadFile(filepath.Join(h.state, ".device-id")); strings.TrimSpace(string(b)) != "keep-me" {
		t.Fatalf(".device-id overwritten: %q", b)
	}
}

func TestMigrationBlocked(t *testing.T) {
	t.Run("foreign app", func(t *testing.T) {
		h := newHarness(t)
		h.enableRollout(t, 100)
		foreign := writeBundle(t, h.apps, "app.wantastic.mac", "1.0.0", "1", "14.0")
		if err := os.WriteFile(filepath.Join(foreign, "Contents", "_MASReceipt"), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
		h.m.Step(context.Background())
		if s := h.m.State(); s.State != PhaseBlockedForeignApp {
			t.Fatalf("state %+v", s)
		}
		if installedID(t, foreign) != "app.wantastic.mac" {
			t.Fatal("foreign app touched")
		}
		if h.hit("/mac/appcast.xml") != 0 {
			t.Fatal("downloaded for a blocked Mac")
		}
		// Re-checked daily, not hourly.
		h.advance(time.Hour)
		h.m.Step(context.Background())
		if s := h.m.State(); s.State != PhaseBlockedForeignApp {
			t.Fatalf("re-checked early: %s", s.State)
		}
	})
	t.Run("no GUI user", func(t *testing.T) {
		h := newHarness(t)
		h.enableRollout(t, 100)
		h.console = false
		h.m.Step(context.Background())
		if s := h.m.State(); s.State != PhaseBlockedNoGUIUser {
			t.Fatalf("state %+v", s)
		}
		if h.hit("/mac/appcast.xml") != 0 {
			t.Fatal("downloaded without a GUI user (the check is before the install)")
		}
		// Retried hourly: once a user logs in, it goes on.
		h.console = true
		h.advance(time.Hour)
		h.m.Step(context.Background()) // blocked -> idle
		h.m.Step(context.Background()) // install
		if s := h.m.State(); s.State != PhaseWaitingUser {
			t.Fatalf("after login %+v", s)
		}
	})
	t.Run("macOS 13", func(t *testing.T) {
		h := newHarness(t)
		h.enableRollout(t, 100)
		h.m.MacOSVersion = func() string { return "13.6.1" }
		h.m.Step(context.Background())
		if s := h.m.State(); s.State != PhaseBlockedOldMacOS {
			t.Fatalf("state %+v", s)
		}
	})
	t.Run("opt-out marker", func(t *testing.T) {
		h := newHarness(t)
		h.enableRollout(t, 100)
		if err := os.WriteFile(filepath.Join(h.state, "no-native"), nil, 0o644); err != nil {
			t.Fatal(err)
		}
		if h.m.Step(context.Background()) || h.hit("/mac/migration.json") != 0 {
			t.Fatal("opted-out Mac checked the rollout")
		}
	})
}

func TestMigrationVerifyFailures(t *testing.T) {
	for _, tc := range []struct {
		name  string
		setup func(h *harness, t *testing.T)
	}{
		{"bad archive signature", func(h *harness, t *testing.T) {
			h.mu.Lock()
			h.archive = append([]byte(nil), h.archive...)
			h.archive[len(h.archive)/2] ^= 0xff
			h.mu.Unlock()
		}},
		{"unsigned appcast", func(h *harness, t *testing.T) {
			content, _, _, _ := SplitSignedFeed(h.appcast)
			h.mu.Lock()
			h.appcast = content
			h.mu.Unlock()
		}},
		{"wrong team", func(h *harness, t *testing.T) {
			h.tools.code["codesign"] = 3
			h.tools.out["codesign"] = "test-requirement: code failed to satisfy specified code requirement(s)"
		}},
		{"not notarized", func(h *harness, t *testing.T) {
			h.tools.code["spctl"] = 3
			h.tools.out["spctl"] = "x: rejected\norigin=Apple Development: X (Y)"
		}},
		{"accepted but not notarized", func(h *harness, t *testing.T) {
			h.tools.out["spctl"] = "x: accepted\nsource=Developer ID\n"
		}},
		{"version mismatch", func(h *harness, t *testing.T) {
			sig := base64.StdEncoding.EncodeToString(ed25519.Sign(h.priv, h.archive))
			content := appcastXML(itemXML("1.0.105", "100010598", "14.0", "", h.srv.URL+"/v1.0.105/Wantastic-macos-1.0.105.zip", sig, int64(len(h.archive))))
			h.mu.Lock()
			h.appcast = SignFeed(content, h.priv)
			h.mu.Unlock()
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h := newHarness(t)
			h.enableRollout(t, 100)
			tc.setup(h, t)
			h.m.Step(context.Background())
			s := h.m.State()
			if s.State != PhaseIdle || s.Failures != 1 || s.LastError == "" || !s.NextAttempt.Equal(t0.Add(time.Hour)) {
				t.Fatalf("state %+v", s)
			}
			entries, _ := os.ReadDir(h.apps)
			if len(entries) != 0 {
				t.Fatalf("/Applications touched: %v", entries)
			}
			if _, err := os.Stat(filepath.Join(h.state, "migration", "download")); !os.IsNotExist(err) {
				t.Fatal("download left behind")
			}
			// Back-off: nothing until the hour is up.
			before := h.hit("/mac/appcast.xml")
			h.m.Step(context.Background())
			if h.hit("/mac/appcast.xml") != before {
				t.Fatal("retried inside the back-off")
			}
		})
	}
}

func TestHandoverAPI(t *testing.T) {
	h := newHarness(t)
	h.install(t)
	tok := h.token(t)

	if w := h.api(t, "ready", "", false); w.Code != http.StatusForbidden {
		t.Fatalf("no token: %d", w.Code)
	}
	if w := h.api(t, "ready", strings.Repeat("0", 64), false); w.Code != http.StatusForbidden {
		t.Fatalf("wrong token: %d", w.Code)
	}
	if w := h.api(t, "ready", tok, true); w.Code != http.StatusForbidden {
		t.Fatalf("browser origin: %d", w.Code)
	}
	r := httptest.NewRequest(http.MethodGet, "/api/migration/ready", nil)
	r.Header.Set(MigrationTokenHeader, tok)
	w := httptest.NewRecorder()
	h.m.ServeMigration(w, r, h.tunnel)
	if w.Code != http.StatusMethodNotAllowed {
		t.Fatalf("GET: %d", w.Code)
	}
	if w := h.api(t, "release", tok, false); w.Code != http.StatusConflict {
		t.Fatalf("release before ready: %d", w.Code)
	}
	if w := h.api(t, "ready", tok, false); w.Code != http.StatusOK {
		t.Fatalf("ready: %d %s", w.Code, w.Body)
	}
	if w := h.api(t, "release", tok, false); w.Code != http.StatusOK {
		t.Fatalf("release: %d %s", w.Code, w.Body)
	}
	if h.tunnel.released != 1 {
		t.Fatal("tunnel not released")
	}
	if err := h.m.TunnelHold(); !errors.Is(err, ErrTunnelHeld) {
		t.Fatalf("no hold while released: %v", err)
	}

	// Commit checks fail (VPN not connected): abort, tunnel back, ready.
	h.tools.out["scutil"] = "* (Disconnected)  X VPN (app.wantastic.mac.direct) \"Wantastic\" [VPN:app.wantastic.mac.direct]\n"
	if w := h.api(t, "commit", tok, false); w.Code != http.StatusConflict {
		t.Fatalf("failing commit: %d", w.Code)
	}
	if s := h.m.State(); s.State != PhaseReady || s.Attempts != 1 || h.tunnel.restores() != 1 {
		t.Fatalf("after failed commit %+v restores %d", s, h.tunnel.restores())
	}
	if err := h.m.TunnelHold(); err != nil {
		t.Fatalf("hold after abort: %v", err)
	}

	// One release per 10 minutes.
	if w := h.api(t, "release", tok, false); w.Code != http.StatusTooManyRequests {
		t.Fatalf("second release: %d", w.Code)
	}
	h.advance(ReleaseInterval)
	h.tools.out["scutil"] = "* (Connected)      X VPN (app.wantastic.mac.direct) \"Wantastic\"     [VPN:app.wantastic.mac.direct]\n"
	if w := h.api(t, "release", tok, false); w.Code != http.StatusOK {
		t.Fatalf("release 2: %d", w.Code)
	}
	if w := h.api(t, "commit", tok, false); w.Code != http.StatusOK {
		t.Fatalf("commit: %d %s", w.Code, w.Body)
	}
	if s := h.m.State(); s.State != PhaseCommitted {
		t.Fatalf("state %s", s.State)
	}
	if len(h.finished) != 1 {
		t.Fatalf("finish script not started: %v", h.finished)
	}
	if b, err := os.ReadFile(h.finished[0]); err != nil || string(b) != string(migrateFinishScript) {
		t.Fatal("finish script not written")
	}
	// The failed commit stopped at the VPN check, before the ping.
	if h.tools.called("ping -c 3 -i 0.5 -t 8 -q 10.6.81.33") != 1 {
		t.Fatalf("hub ping: %v", h.tools.calls)
	}
	// Committed with the app installed: the daemon's tunnel stays down.
	if err := h.m.TunnelHold(); !errors.Is(err, ErrTunnelHeld) {
		t.Fatalf("no hold when committed: %v", err)
	}
}

func TestHandoverLeaseExpiry(t *testing.T) {
	h := newHarness(t)
	h.install(t)
	tok := h.token(t)
	h.api(t, "ready", tok, false)
	if w := h.api(t, "release", tok, false); w.Code != http.StatusOK {
		t.Fatal(w.Code)
	}
	h.m.stopLease() // the test drives the clock, not the timer
	h.advance(LeaseDuration - time.Second)
	h.m.leaseCheck()
	if s := h.m.State(); s.State != PhaseReleased {
		t.Fatalf("lease ended early: %s", s.State)
	}
	h.advance(time.Second)
	h.m.leaseCheck()
	deadline := time.Now().Add(2 * time.Second)
	for h.tunnel.restores() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if s := h.m.State(); s.State != PhaseReady || h.tunnel.restores() != 1 {
		t.Fatalf("after lease %+v restores %d", s, h.tunnel.restores())
	}
	// A commit after the lease is refused.
	if w := h.api(t, "commit", tok, false); w.Code != http.StatusConflict {
		t.Fatalf("late commit: %d", w.Code)
	}
}

func TestHandoverThreeFailures(t *testing.T) {
	h := newHarness(t)
	h.install(t)
	tok := h.token(t)
	for i := 0; i < MaxHandoverAttempts; i++ {
		if w := h.api(t, "ready", tok, false); w.Code != http.StatusOK && i == 0 {
			t.Fatal(w.Code)
		}
		if w := h.api(t, "release", tok, false); w.Code != http.StatusOK {
			t.Fatalf("release %d: %d %s", i, w.Code, w.Body)
		}
		if w := h.api(t, "abort", tok, false); w.Code != http.StatusOK {
			t.Fatal(w.Code)
		}
		h.advance(ReleaseInterval)
	}
	if s := h.m.State(); s.State != PhaseWaitingUser || s.LastError == "" {
		t.Fatalf("after 3 aborts %+v", s)
	}
}

func TestStartupHold(t *testing.T) {
	set := func(h *harness, p MigrationPhase) {
		s := MigrationState{}
		s.To(p, t0)
		if p == PhaseReleased {
			s.LeaseUntil = t0.Add(LeaseDuration)
		}
		if err := SaveMigrationState(StatePath(h.state), s); err != nil {
			t.Fatal(err)
		}
	}
	t.Run("released stops the native tunnel, then resumes the daemon", func(t *testing.T) {
		h := newHarness(t)
		set(h, PhaseReleased)
		if err := h.m.StartupHold(); err != nil {
			t.Fatalf("hold: %v", err)
		}
		if s := h.m.State(); s.State != PhaseReady || s.RollingBack {
			t.Fatalf("state %+v", s)
		}
		if h.tools.called("scutil --nc stop 40BB6DDC-E7F0-472E-9744-DA1A9BD56B70") != 1 {
			t.Fatalf("native tunnel not stopped: %v", h.tools.calls)
		}
	})
	t.Run("released with a native tunnel that does not stop holds, then retries", func(t *testing.T) {
		h := newHarness(t)
		set(h, PhaseReleased)
		h.tools.stopIgnored = true
		err := h.m.StartupHold()
		if !errors.Is(err, ErrTunnelHeld) || !errors.Is(err, ErrNativeStopUnverified) {
			t.Fatalf("hold: %v", err)
		}
		if s := h.m.State(); s.State != PhaseReleased || !s.RollingBack {
			t.Fatalf("state %+v", s)
		}
		if err := h.m.TunnelHold(); !errors.Is(err, ErrTunnelHeld) {
			t.Fatalf("tunnel hold: %v", err)
		}
		h.tools.mu.Lock()
		h.tools.stopIgnored = false
		h.tools.mu.Unlock()
		if err := h.m.StartupHold(); err != nil {
			t.Fatalf("recheck: %v", err)
		}
		if s := h.m.State(); s.State != PhaseReady {
			t.Fatalf("state %+v", s)
		}
	})
	t.Run("committed reruns finish and holds", func(t *testing.T) {
		h := newHarness(t)
		writeBundle(t, h.apps, DirectAppBundleID, "1.0.105", "100010599", "14.0")
		set(h, PhaseCommitted)
		if err := h.m.StartupHold(); !errors.Is(err, ErrTunnelHeld) {
			t.Fatalf("hold: %v", err)
		}
		if len(h.finished) != 1 {
			t.Fatal("finish not rerun")
		}
	})
	t.Run("done with the app holds (F19)", func(t *testing.T) {
		h := newHarness(t)
		writeBundle(t, h.apps, DirectAppBundleID, "1.0.105", "100010599", "14.0")
		set(h, PhaseDone)
		if err := h.m.StartupHold(); !errors.Is(err, ErrTunnelHeld) {
			t.Fatalf("hold: %v", err)
		}
		if err := h.m.TunnelHold(); !errors.Is(err, ErrTunnelHeld) {
			t.Fatalf("tunnel hold: %v", err)
		}
		if len(h.finished) != 0 {
			t.Fatal("finish rerun after done")
		}
	})
	t.Run("done with the extension still active holds without the app", func(t *testing.T) {
		// The system extension runs apart from the bundle on disk: a
		// trashed or replaced app is no evidence the native tunnel is gone.
		h := newHarness(t)
		writeBundle(t, h.apps, "app.wantastic.mac", "1.0.0", "1", "14.0")
		set(h, PhaseDone)
		if err := h.m.StartupHold(); !errors.Is(err, ErrTunnelHeld) {
			t.Fatalf("hold: %v", err)
		}
	})
	t.Run("done with the native tunnel gone releases the hold", func(t *testing.T) {
		h := newHarness(t)
		set(h, PhaseDone)
		h.tools.out["systemextensionsctl"] = "0 extension(s)\n"
		h.tools.out["scutil"] = "Available network connection services in the current set (*=enabled):\n"
		if err := h.m.StartupHold(); err != nil {
			t.Fatalf("hold: %v", err)
		}
		if err := h.m.TunnelHold(); err != nil {
			t.Fatalf("tunnel hold: %v", err)
		}
	})
	t.Run("done: no evidence keeps holding", func(t *testing.T) {
		for name, mod := range map[string]func(h *harness){
			"systemextensionsctl fails": func(h *harness) { h.tools.code["systemextensionsctl"] = 1 },
			"unreadable list":           func(h *harness) { h.tools.out["systemextensionsctl"] = "garbage" },
			"scutil fails": func(h *harness) {
				h.tools.out["systemextensionsctl"] = "0 extension(s)\n"
				h.tools.code["scutil"] = 1
			},
			"vpn still up": func(h *harness) {
				h.tools.out["systemextensionsctl"] = "0 extension(s)\n"
			},
		} {
			h := newHarness(t)
			set(h, PhaseDone)
			mod(h)
			if err := h.m.StartupHold(); !errors.Is(err, ErrTunnelHeld) {
				t.Fatalf("%s: hold %v", name, err)
			}
		}
	})
	t.Run("corrupt state fails open", func(t *testing.T) {
		h := newHarness(t)
		writeBundle(t, h.apps, DirectAppBundleID, "1.0.105", "100010599", "14.0")
		os.MkdirAll(filepath.Join(h.state, "migration"), 0o755)
		os.WriteFile(StatePath(h.state), []byte(`{"state":"done"`), 0o644)
		if err := h.m.StartupHold(); err != nil {
			t.Fatalf("hold: %v", err)
		}
		if err := h.m.TunnelHold(); err != nil {
			t.Fatalf("tunnel hold: %v", err)
		}
	})
	t.Run("unreadable state dir fails open", func(t *testing.T) {
		m := &Migrator{StateDir: "/nonexistent/wantastic-test", ApplicationsDir: t.TempDir(), Now: time.Now}
		if err := m.StartupHold(); err != nil {
			t.Fatalf("hold: %v", err)
		}
	})
	t.Run("nil migrator", func(t *testing.T) {
		var m *Migrator
		if m.StartupHold() != nil || m.TunnelHold() != nil || m.Status() != nil {
			t.Fatal("nil migrator holds")
		}
	})
}

func TestWaitingUserDeferAndTrash(t *testing.T) {
	h := newHarness(t)
	h.install(t)
	day := 24 * time.Hour
	opens := func() int { return h.tools.called("launchctl asuser 501") }
	if opens() != 1 {
		t.Fatalf("opens %d", opens())
	}
	for d := 1; d <= 13; d++ {
		h.advance(day)
		h.m.Step(context.Background())
	}
	if opens() != 4 { // days 0, 1, 3, 7
		t.Fatalf("opens after 13 days: %d", opens())
	}
	h.advance(day)
	h.m.Step(context.Background())
	if s := h.m.State(); s.State != PhaseDeferred {
		t.Fatalf("day 14: %s", s.State)
	}
	// Deferred: the app stays installed (D5), a reminder every 30 days.
	if _, err := os.Stat(filepath.Join(h.apps, "Wantastic.app")); err != nil {
		t.Fatal("app removed on deferral")
	}
	n := opens()
	h.advance(29 * day)
	h.m.Step(context.Background())
	if opens() != n {
		t.Fatal("reminder before 30 days")
	}
	h.advance(day)
	h.m.Step(context.Background())
	if opens() != n+1 {
		t.Fatal("no reminder at 30 days")
	}

	// The user trashes the app while waiting: deferred at once, offered
	// again after 30 days.
	h2 := newHarness(t)
	h2.install(t)
	os.RemoveAll(filepath.Join(h2.apps, "Wantastic.app"))
	h2.m.Step(context.Background())
	if s := h2.m.State(); s.State != PhaseDeferred || s.Refusals != 1 {
		t.Fatalf("trashed: %+v", s)
	}
	h2.advance(TrashedRetryAfter)
	h2.m.Step(context.Background())
	if s := h2.m.State(); s.State != PhaseIdle {
		t.Fatalf("not offered again: %s", s.State)
	}
}

func TestMigrateNowSkipsRolloutOnly(t *testing.T) {
	h := newHarness(t)
	// No migration.json, but forced.
	s, err := h.m.MigrateNow(context.Background(), false)
	if err != nil || s.State != PhaseWaitingUser || !s.Forced {
		t.Fatalf("%+v %v", s, err)
	}
	if h.hit("/mac/migration.json") != 0 {
		t.Fatal("forced migration read the rollout")
	}
	// The other checks still apply.
	h2 := newHarness(t)
	writeBundle(t, h2.apps, "app.wantastic.mac", "1.0.0", "1", "14.0")
	if s, err := h2.m.MigrateNow(context.Background(), false); err == nil || s.State != PhaseBlockedForeignApp {
		t.Fatalf("forced over a foreign app: %+v %v", s, err)
	}
}

func TestUpgradesOlderDirectApp(t *testing.T) {
	h := newHarness(t)
	writeBundle(t, h.apps, DirectAppBundleID, "1.0.104", "100010499", "14.0")
	h.install(t)
	out, _ := exec.Command("/usr/bin/plutil", "-extract", "CFBundleVersion", "raw", "-o", "-",
		filepath.Join(h.apps, "Wantastic.app", "Contents", "Info.plist")).Output()
	if strings.TrimSpace(string(out)) != "100010599" {
		t.Fatalf("installed version %s", out)
	}
}

func TestParsers(t *testing.T) {
	list := "enabled\tactive\tteamID\tbundleID (version)\tname\t[state]\n" +
		"*\t*\t7R6PNABZ7H\tapp.wantastic.mac.direct.tunnel (1.0.105/100010599)\tWantastic Tunnel\t[activated waiting for user]\n"
	if SysexActivated(list, NativeTeamID, DirectTunnelBundleID) {
		t.Fatal("waiting for user counted as activated")
	}
	if SysexActivated(strings.Replace(list, "[activated waiting for user]", "[activated enabled]", 1), "W5364U7YZB", DirectTunnelBundleID) {
		t.Fatal("other team counted")
	}
	if SysexActivated("garbage", NativeTeamID, DirectTunnelBundleID) {
		t.Fatal("garbage counted")
	}
	if VPNConnected("* (Connected) X VPN (app.wantastic.mac) \"Wantastic\" [VPN:app.wantastic.mac]\n", DirectAppBundleID) {
		t.Fatal("store app's VPN counted for the direct app")
	}
}

// A tick that finds the lease expired before the timer did (the clock jumped
// over a sleep) must abort and bring the tunnel back without deadlocking on
// the migrator's own lock.
func TestStepAbortsExpiredLeaseWithoutDeadlock(t *testing.T) {
	h := newHarness(t)
	h.install(t)
	tok := h.token(t)
	h.api(t, "ready", tok, false)
	if w := h.api(t, "release", tok, false); w.Code != http.StatusOK {
		t.Fatal(w.Code)
	}
	h.m.stopLease()
	h.advance(LeaseDuration + time.Minute)
	done := make(chan struct{})
	go func() {
		h.m.Step(context.Background())
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Step deadlocked on an expired lease")
	}
	deadline := time.Now().Add(2 * time.Second)
	for h.tunnel.restores() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if s := h.m.State(); s.State != PhaseReady || h.tunnel.restores() != 1 {
		t.Fatalf("after the tick %+v restores %d", s, h.tunnel.restores())
	}
}

// Every Mac starts the daemon through StartupHold; one that never migrated
// must not get a migration directory or lock file from it.
func TestStartupHoldCreatesNothing(t *testing.T) {
	h := newHarness(t)
	if err := h.m.StartupHold(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(h.state, "migration")); !os.IsNotExist(err) {
		t.Fatalf("migration dir created: %v", err)
	}
}
