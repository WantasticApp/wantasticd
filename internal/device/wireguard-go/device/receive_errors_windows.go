package device

import (
	"errors"
	"syscall"

	"golang.org/x/sys/windows"
)

// isIgnorableReceiveError reports whether a receive error is an ICMP error
// reported on the UDP socket (WSAECONNRESET for port unreachable,
// WSAENETRESET for TTL expiry) rather than a fault of the socket itself. The
// RIO path returns these as a raw Errno.
func isIgnorableReceiveError(err error) bool {
	for _, errno := range [...]syscall.Errno{
		windows.WSAECONNRESET,
		windows.WSAENETRESET,
		windows.WSAECONNREFUSED,
		windows.WSAEHOSTUNREACH,
		windows.WSAENETUNREACH,
		syscall.ECONNREFUSED,
		syscall.EHOSTUNREACH,
		syscall.ENETUNREACH,
	} {
		if errors.Is(err, errno) {
			return true
		}
	}
	return false
}
