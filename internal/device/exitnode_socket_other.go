//go:build !darwin

package device

import "syscall"

func exitIPv6SocketControl() func(string, string, syscall.RawConn) error { return nil }
