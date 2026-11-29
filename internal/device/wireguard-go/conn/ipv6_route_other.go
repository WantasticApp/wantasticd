//go:build !darwin

package conn

import "net"

func PreferredIPv6Interface() string { return "" }

func bindPreferredIPv6Interface(*net.UDPConn) []byte { return nil }
