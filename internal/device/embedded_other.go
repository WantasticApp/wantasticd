//go:build !darwin && !android

package device

import (
	"errors"
	"net/netip"

	"wantastic-agent/internal/device/wireguard-go/tun"
)

var errEmbeddedUnsupported = errors.New("embedded mode is only available on darwin, ios and android")

// EnableEmbedded fails: only the app hosts (the macOS and iOS packet tunnel
// extensions, the Android VpnService) run an embedded engine.
func EnableEmbedded(int, func()) error { return errEmbeddedUnsupported }

// DisableEmbedded does nothing; embedded mode is never on here.
func DisableEmbedded() {}

// SetEmbeddedTUN fails: embedded mode is never on here.
func SetEmbeddedTUN(int) error { return errEmbeddedUnsupported }

// startEmbeddedTUN is never reached: embedded mode is never on here.
func (d *Device) startEmbeddedTUN(*embeddedHost) (tun.Device, error) {
	return nil, errEmbeddedUnsupported
}

// recordRouteOS reports false: route changes always run the OS command.
func recordRouteOS(netip.Prefix, bool) bool { return false }
