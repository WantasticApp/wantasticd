//go:build android

package device

import (
	"fmt"

	"wantastic-agent/internal/device/wireguard-go/tun"
)

// embeddedTUNSwaps is true: VpnService.Builder takes routes, DNS and MTU
// only at establish(), so every change of them gives the core a new fd.
const embeddedTUNSwaps = true

// embeddedRoutesInProcess does nothing: the in-process IPv6 route lookup is
// darwin's; Android has no netstat to avoid.
func embeddedRoutesInProcess(bool) {}

// openEmbeddedTUN opens a tun.Device on a duplicate of the VpnService fd.
// The unmonitored variant: an app cannot open the netlink route socket the
// monitored one listens on. The MTU is the one the host passed to
// VpnService.Builder.
func openEmbeddedTUN(fd, _ int) (tun.Device, string, error) {
	nfd, err := dupTUNFD(fd)
	if err != nil {
		return nil, "", err
	}
	dev, name, err := tun.CreateUnmonitoredTUNFromFD(nfd)
	if err != nil {
		// The os.File made of nfd closes it when collected.
		return nil, "", fmt.Errorf("tun fd %d: %w", fd, err)
	}
	return dev, name, nil
}
