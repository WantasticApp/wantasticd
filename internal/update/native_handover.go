package update

import "errors"

// Identifiers of the direct (Developer ID) flavour of the native macOS app
// (docs/macos-native-migration.md 1.2).
const (
	NativeTeamID         = "7R6PNABZ7H"
	DirectAppBundleID    = "app.wantastic.mac.direct"
	DirectTunnelBundleID = "app.wantastic.mac.direct.tunnel"
	// MigrationTokenHeader carries the handover token on /api/migration/*.
	MigrationTokenHeader = "X-Wantastic-Migration"
)

// TunnelControl is what the migration needs from the running daemon: take
// its WireGuard tunnel down while the API stays up, bring it back, and the
// hub's overlay address for the end-to-end commit check.
type TunnelControl interface {
	ReleaseTunnel() error
	RestoreTunnel() error
	HubAddress() string
}

// MigrationStatus is the read-only migration object in /api/status and
// `wantasticd status`.
type MigrationStatus struct {
	State     MigrationPhase `json:"state"`
	Since     string         `json:"since,omitempty"`
	LastError string         `json:"last_error,omitempty"`
}

// ErrTunnelHeld means the daemon must not bring its tunnel up: the native
// app owns (or is taking over) this device's WireGuard key. One key, one
// live tunnel (docs 2.4, F19).
var ErrTunnelHeld = errors.New("the Wantastic app runs this device's tunnel now (migration)")
