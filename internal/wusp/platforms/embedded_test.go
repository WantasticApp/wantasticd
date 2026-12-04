package platforms

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"

	"wantastic-agent/internal/wusp"
)

// TestEmbeddedBackendRunsNoCommands checks an app-extension backend: its
// commands fail as missing tools, account and DNS control are not offered,
// and its state lives in WANTASTIC_STATE_DIR.
func TestEmbeddedBackendRunsNoCommands(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("WANTASTIC_STATE_DIR", dir)
	b := newHostBackend(KindMacOS, Options{Embedded: true})
	if !b.embedded || b.useSystemd || b.ntp != nil {
		t.Fatalf("embedded backend: embedded=%v systemd=%v ntp=%v", b.embedded, b.useSystemd, b.ntp != nil)
	}
	if b.statePath != filepath.Join(dir, "usp-macos.json") {
		t.Fatalf("state path %s, want it in the state directory", b.statePath)
	}
	_, err := b.commandRunner(context.Background(), "scutil", "--get", "ComputerName")
	if err == nil || !isMissingTool(err) {
		t.Fatalf("command in embedded mode: %v", err)
	}
	if b.osUsersFor() != nil {
		t.Fatal("the account backend is offered inside the app extension")
	}
	err = b.setDNSServers(context.Background(), wusp.String("1.1.1.1"))
	if !errors.Is(err, wusp.ErrUSPPathUnsupported) {
		t.Fatalf("DNS set in embedded mode: %v", err)
	}
	msg, err := b.Collect(context.Background())
	if err != nil || msg == nil {
		t.Fatalf("collect: %v", err)
	}
	// The LAN neighbour table is not read inside the app extension. Off macOS
	// a KindMacOS backend takes the generic collect path, which has no
	// neighbour section at all; it must still not report one as installed.
	native := desktopKind(KindMacOS)
	if v, ok := msg.Get(wusp.WUSPNeighborsPrefix + "Installed"); (native && !ok) || (ok && v.AsBool()) {
		t.Fatalf("neighbours installed in embedded mode: %v %v", v, ok)
	}
	for _, f := range msg.Fields {
		if strings.HasPrefix(f.Path, wusp.WUSPNeighborsPrefix+"Neighbor.") {
			t.Fatalf("embedded collect reported a LAN neighbour: %s", f.Path)
		}
	}

	// The daemon's backend is unchanged.
	if b := newHostBackend(KindMacOS, Options{}); b.embedded || b.statePath != defaultStatePath(KindMacOS) {
		t.Fatalf("daemon backend: embedded=%v state %s", b.embedded, b.statePath)
	}

	// The app extension's field set is the macOS desktop collector's; the
	// generic path a KindMacOS backend takes elsewhere is not what ships.
	if !native {
		return
	}
	// Only what the App Store data declaration lists is sent (Catalog.swift
	// consent.collect, docs/app-store/privacy-label.md): no processor name,
	// memory, uptime, NTP servers or per-interface traffic counters.
	for _, f := range msg.Fields {
		for _, banned := range []string{
			"Device.DeviceInfo.UpTime", "Device.DeviceInfo.MemoryStatus.", ".Processor.1.Alias",
			"Device.Time.NTPServer", ".Stats.",
		} {
			if strings.Contains(f.Path, banned) {
				t.Fatalf("embedded collect sent an undeclared field: %s", f.Path)
			}
		}
	}
}
