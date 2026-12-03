//go:build !linux && !darwin

package portmap

import (
	"errors"
	"net/netip"
)

// defaultGateway is not read on this platform: NAT-PMP is skipped and UPnP
// (which discovers the gateway itself) is used.
func defaultGateway() (netip.Addr, error) {
	return netip.Addr{}, errors.New("default gateway lookup not supported on this platform")
}
