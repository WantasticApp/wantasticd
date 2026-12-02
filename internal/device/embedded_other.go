//go:build !darwin

package device

import (
	"errors"

	"wantastic-agent/internal/device/wireguard-go/tun"
)

var errEmbeddedDarwinOnly = errors.New("embedded mode is only available on darwin")

// EnableEmbedded fails: only darwin hosts an embedded engine (the macOS app
// extension).
func EnableEmbedded(int, func()) error { return errEmbeddedDarwinOnly }

// DisableEmbedded does nothing; embedded mode is never on here.
func DisableEmbedded() {}

// startEmbeddedTUN is never reached: only darwin can enable embedded mode.
func (d *Device) startEmbeddedTUN(*embeddedHost) (tun.Device, error) {
	return nil, errEmbeddedDarwinOnly
}
