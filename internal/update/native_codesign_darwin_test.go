//go:build darwin

package update

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// T2: the codesign and spctl checks run for real against fixtures, with
// positive controls, so a malformed requirement (which also "rejects") can
// not pass as a working check. Read-only on anything outside temp dirs.

func realRun(ctx context.Context, name string, args ...string) ([]byte, error) {
	return runCommand(ctx, name, args...)
}

// adHocSign signs the sysex, then the app, ad hoc (codesign -s -).
func adHocSign(t *testing.T, app string) {
	t.Helper()
	for _, path := range []string{filepath.Join(app, sysexRelPath), app} {
		if out, err := exec.Command("/usr/bin/codesign", "--force", "--sign", "-", path).CombinedOutput(); err != nil {
			t.Skipf("ad-hoc signing unavailable: %v %s", err, out)
		}
	}
}

func TestRequirementPositiveControl(t *testing.T) {
	if err := CheckRequirement(context.Background(), realRun, "/bin/ls", "anchor apple"); err != nil {
		t.Fatalf("/bin/ls does not satisfy anchor apple: %v", err)
	}
	// The same check with a team the platform binary cannot have is a
	// rejection (exit 3), not an error.
	err := CheckRequirement(context.Background(), realRun, "/bin/ls", `anchor apple generic and certificate leaf[subject.OU] = "7R6PNABZ7H"`)
	if !errors.Is(err, ErrRequirementNotMet) {
		t.Fatalf("got %v, want a rejection", err)
	}
	// A malformed requirement is an error, never a pass, and not reported
	// as a plain rejection either.
	err = CheckRequirement(context.Background(), realRun, "/bin/ls", "= anchor (")
	if err == nil || errors.Is(err, ErrRequirementNotMet) {
		t.Fatalf("malformed requirement: %v", err)
	}
}

func TestDeveloperIDRequirementOnNotarizedThirdPartyApp(t *testing.T) {
	// LuLu (Objective-See, Developer ID, notarized) when installed: the
	// production template with its team and identifier must pass, and spctl
	// must report it notarized. This proves the template and the parser on
	// a real Developer ID app.
	const app = "/Applications/LuLu.app"
	if _, err := os.Stat(app); err != nil {
		t.Skip("no notarized third-party app at " + app)
	}
	if err := CheckRequirement(context.Background(), realRun, app, TeamRequirement("com.objective-see.lulu.app", "VBG97UB4TA")); err != nil {
		t.Fatalf("Developer ID template rejected a Developer ID app: %v", err)
	}
	if err := CheckNotarized(context.Background(), realRun, app); err != nil {
		t.Fatalf("spctl parser: %v", err)
	}
	// Our team on their app: rejected.
	if err := CheckRequirement(context.Background(), realRun, app, DeveloperIDRequirement("com.objective-see.lulu.app")); !errors.Is(err, ErrRequirementNotMet) {
		t.Fatalf("our team accepted on another team's app: %v", err)
	}
}

func TestDeveloperIDRequirementRejectsAppleDevelopment(t *testing.T) {
	// The store dev build on this Mac is signed Apple Development by our
	// team: not Developer ID, so rejected, and not notarized.
	const app = "/Applications/Wantastic.app"
	if id := installedID(t, app); id != "app.wantastic.mac" {
		t.Skip("no Apple Development build at " + app)
	}
	if err := CheckRequirement(context.Background(), realRun, app, DeveloperIDRequirement("app.wantastic.mac")); !errors.Is(err, ErrRequirementNotMet) {
		t.Fatalf("Apple Development accepted: %v", err)
	}
	if err := CheckNotarized(context.Background(), realRun, app); err == nil {
		t.Fatal("Apple Development build passed spctl")
	}
}

func TestDeveloperIDRequirementRejectsAdHoc(t *testing.T) {
	app := writeBundle(t, t.TempDir(), DirectAppBundleID, "1.0.105", "100010599", "14.0")
	adHocSign(t, app)
	// Positive control: the ad-hoc signature itself is valid.
	if out, err := exec.Command("/usr/bin/codesign", "--verify", "--deep", "--strict", app).CombinedOutput(); err != nil {
		t.Fatalf("ad-hoc fixture does not verify: %v %s", err, out)
	}
	if err := CheckRequirement(context.Background(), realRun, app, `identifier "`+DirectAppBundleID+`"`); err != nil {
		t.Fatalf("identifier-only requirement: %v", err)
	}
	if err := CheckRequirement(context.Background(), realRun, app, DeveloperIDRequirement(DirectAppBundleID)); !errors.Is(err, ErrRequirementNotMet) {
		t.Fatalf("ad-hoc accepted as Developer ID: %v", err)
	}
	if err := CheckNotarized(context.Background(), realRun, app); err == nil {
		t.Fatal("ad-hoc app passed spctl")
	}
}

// TestAdHocDryRun runs download, verify and install end to end with the
// real ditto, codesign, spctl and plutil on an ad-hoc signed app: with the
// production requirement it is refused and /Applications (a temp dir) stays
// empty; with an identifier-only requirement and no notarization check (the
// only differences) it installs. launchctl and the commit tools are fakes.
func TestAdHocDryRun(t *testing.T) {
	for _, production := range []bool{true, false} {
		h := newHarness(t)
		src := t.TempDir()
		app := writeBundle(t, src, DirectAppBundleID, "1.0.105", "100010599", "14.0")
		adHocSign(t, app)
		zip := filepath.Join(t.TempDir(), "a.zip")
		if out, err := exec.Command("/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, zip).CombinedOutput(); err != nil {
			t.Fatalf("ditto: %v %s", err, out)
		}
		data, _ := os.ReadFile(zip)
		sig := base64.StdEncoding.EncodeToString(ed25519.Sign(h.priv, data))
		h.mu.Lock()
		h.archive = data
		h.appcast = SignFeed(appcastXML(itemXML("1.0.105", "100010599", "14.0", "", h.srv.URL+"/v1.0.105/Wantastic-macos-1.0.105.zip", sig, int64(len(data)))), h.priv)
		h.mu.Unlock()

		h.m.Run = func(ctx context.Context, name string, args ...string) ([]byte, error) {
			switch filepath.Base(name) {
			case "codesign", "spctl", "plutil", "ditto":
				return runCommand(ctx, name, args...)
			}
			return h.tools.run(ctx, name, args...)
		}
		if !production {
			h.m.Requirement = func(id string) string { return `identifier "` + id + `"` }
			h.m.RequireNotarization = false
		}
		h.enableRollout(t, 100)
		h.m.Step(context.Background())
		s := h.m.State()
		installed := installedID(t, filepath.Join(h.apps, "Wantastic.app"))
		if production {
			if s.State != PhaseIdle || !strings.Contains(s.LastError, "does not satisfy") || installed != "" {
				t.Fatalf("production checks on ad hoc: %+v installed %q", s, installed)
			}
			continue
		}
		if s.State != PhaseWaitingUser || installed != DirectAppBundleID {
			t.Fatalf("dry run: %+v installed %q", s, installed)
		}
		// The installed copy still carries a valid signature.
		if out, err := exec.Command("/usr/bin/codesign", "--verify", "--deep", "--strict", filepath.Join(h.apps, "Wantastic.app")).CombinedOutput(); err != nil {
			t.Fatalf("installed app does not verify: %v %s", err, out)
		}
	}
}
