//go:build !darwin

package conn

import (
	"net"
	"net/netip"
)

func PreferredIPv6Interface() string { return "" }

func bindPreferredIPv6Interface(*net.UDPConn) ipv6Pin { return ipv6Pin{} }

func repinIPv6Source(pin ipv6Pin, _ []netip.Addr) (ipv6Pin, bool) { return pin, false }
