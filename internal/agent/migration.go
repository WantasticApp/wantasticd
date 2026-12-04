package agent

import (
	"context"
	"net/http"
	"sync/atomic"

	"wantastic-agent/internal/update"
)

// Migration is the macOS daemon's move to the native app
// (docs/macos-native-migration.md section 2; update.Migrator). Only the
// daemon on darwin sets one (cmd/wantasticd). The embedded core and Linux
// and Windows never do, so with none set nothing here changes behaviour.
type Migration interface {
	// Step runs at most one migration step per update tick; true means it
	// did work that takes the place of this tick's daemon update.
	Step(ctx context.Context) bool
	// TunnelHold is non-nil while the daemon must keep its tunnel down.
	TunnelHold() error
	// Status is the read-only object for /api/status (nil: nothing to show).
	Status() any
	// ServeMigration serves /api/migration/*.
	ServeMigration(w http.ResponseWriter, r *http.Request, tc update.TunnelControl)
}

type migrationBox struct{ m Migration }

var migration atomic.Pointer[migrationBox]

// SetMigration installs the daemon's migration (nil removes it).
func SetMigration(m Migration) {
	if m == nil {
		migration.Store(nil)
		return
	}
	migration.Store(&migrationBox{m: m})
}

func currentMigration() Migration {
	if b := migration.Load(); b != nil {
		return b.m
	}
	return nil
}

// tunnelHold is the migration's hold, nil without a migration.
func tunnelHold() error {
	if m := currentMigration(); m != nil {
		return m.TunnelHold()
	}
	return nil
}

// ReleaseTunnel takes the WireGuard tunnel down for the native app's
// takeover; the daemon, its API and the tray stay up.
func (a *Agent) ReleaseTunnel() error { return a.Disconnect() }

// RestoreTunnel brings it back after an aborted handover.
func (a *Agent) RestoreTunnel() error { return a.Connect() }

// HubAddress is the hub's overlay address, pinged by the commit check.
func (a *Agent) HubAddress() string {
	if a == nil || a.config == nil {
		return ""
	}
	return tunnelGateway(a.config.Interface.DNS)
}

func (s *APIServer) handleMigration(w http.ResponseWriter, r *http.Request) {
	m := currentMigration()
	if m == nil {
		http.NotFound(w, r)
		return
	}
	m.ServeMigration(w, r, s.agent)
}

// accountsLocked refuses account changes while the native app is taking
// over or owns the device: the files must not change under its core.
func (s *APIServer) accountsLocked(w http.ResponseWriter) bool {
	if err := tunnelHold(); err != nil {
		http.Error(w, "migrating: "+err.Error(), http.StatusConflict)
		return true
	}
	return false
}
