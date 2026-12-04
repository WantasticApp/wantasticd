package device

import (
	"testing"

	"wantastic-agent/internal/config"
)

// The iOS core runs with GOOS "ios" while the exit-node engine plans for
// darwin in embedded mode; ExitStatus must report what the engine does, or
// the app shows the exit-node picker and the offer as unsupported.
func TestExitStatusFollowsEngineOS(t *testing.T) {
	if client, reason := exitSupport("ios"); client || reason == "" {
		t.Fatalf("raw ios: client=%v reason=%q; want unsupported (the case the engine OS avoids)", client, reason)
	}
	for _, goos := range []string{"darwin", "linux", "windows"} {
		if client, reason := exitSupport(goos); !client || reason != "" {
			t.Fatalf("%s: client=%v reason=%q", goos, client, reason)
		}
	}

	if !embedded.CompareAndSwap(nil, newEmbeddedHost(-1, nil)) {
		t.Fatal("embedded mode is already on")
	}
	t.Cleanup(func() { embedded.Store(nil) })
	// The embedded core always runs a TUN (the extension's utun).
	d := &Device{config: &config.Config{Interface: config.Interface{MTU: 1420, TUNMode: true}}, exitGuard: newExitGuard()}
	if os := d.exitHost().OS; os != "darwin" {
		t.Fatalf("embedded exit host OS = %q", os)
	}
	st := d.ExitStatus()
	if !st.ClientSupported || !st.Supported || st.UnsupportedReason != "" {
		t.Fatalf("embedded ExitStatus = %+v; want client and offer supported", st)
	}
}
