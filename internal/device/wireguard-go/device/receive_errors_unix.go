//go:build !windows

package device

import (
	"errors"
	"syscall"
)

// isIgnorableReceiveError reports whether a receive error is an ICMP error
// queued on the UDP socket (port or host unreachable) rather than a fault of
// the socket itself.
func isIgnorableReceiveError(err error) bool {
	return errors.Is(err, syscall.ECONNREFUSED) ||
		errors.Is(err, syscall.EHOSTUNREACH) ||
		errors.Is(err, syscall.ENETUNREACH)
}
