// Package embedcore is the Go core of the Wantastic apps (macOS, iOS and
// Android): the same agent as wantasticd, run in embedded mode inside a
// host process that owns the TUN and applies addresses, routes and DNS
// itself. It has no cgo and no exports; internal/libwantastic wraps it in
// the wt_* C interface. The contract shared by every platform is
// docs/embed-core-contract.md.
package embedcore

import (
	"errors"

	"wantastic-agent/internal/auth"
	"wantastic-agent/internal/device"
	"wantastic-agent/internal/platform/sockprotect"
)

// The device identity of an app comes from its state directory, never from
// machineid (ioreg on macOS: no subprocesses in an app). It holds from the
// first op, so claim.wait and config.from_claim before wt_start present the
// device the running core will be.
func init() { auth.UseStateDirIdentity(true) }

// Start runs the engine in embedded mode with the account configuration
// JSON (empty: the one stored in stateDir). tunFD is the host's open TUN, or
// -1 when the TUN comes later through SetTUN (Android).
func Start(configJSON string, tunFD int, stateDir string) error {
	return start(configJSON, tunFD, stateDir)
}

// Stop stops the engine. A TUN fd given to Start stays open; one given to
// SetTUN is closed.
func Stop() { stop() }

// Request answers one request: {"op": "...", ...args} in, {"ok": bool,
// "error": "...", ...result} out.
func Request(raw []byte) []byte { return request(raw) }

// SettingsJSON returns the network settings document the host applies, and
// records that the host has seen it: a settings event that would show the
// same document again is not delivered.
func SettingsJSON() []byte {
	b := settingsJSON()
	events.sawSettings(b)
	return b
}

// SetEventHook sets (nil: removes) the function called with "settings" when
// SettingsJSON changed and "state" when the tunnel state did. It runs on a
// core goroutine, never on the one that made the change.
func SetEventHook(fn func(kind string)) { events.setHook(fn) }

// SetTUN hands the running core a new TUN fd, which the core then owns:
// the tunnel moves to it without a restart and the previous fd given here
// is closed. On error fd stays the caller's.
func SetTUN(fd int) error {
	if core.session() == nil {
		return errors.New("the core is not running")
	}
	return device.SetEmbeddedTUN(fd)
}

// SetProtect installs (nil: removes) the function called with the fd of
// every socket the core creates, before it binds or connects
// (docs/embed-core-contract.md §6). Install it before Start.
func SetProtect(fn func(fd int) error) { sockprotect.SetHook(fn) }
