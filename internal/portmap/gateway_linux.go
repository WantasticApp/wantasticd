//go:build linux

package portmap

import (
	"net/netip"
	"os"
)

// defaultGateway returns the IPv4 default gateway from the kernel routing
// table (Linux, OpenWrt and Android).
func defaultGateway() (netip.Addr, error) {
	f, err := os.Open("/proc/net/route")
	if err != nil {
		return netip.Addr{}, err
	}
	defer f.Close()
	return parseProcNetRoute(f)
}
