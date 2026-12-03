//go:build !cgo || !linux

package sdk

// RegRead is unavailable without cgo, and off Linux: /dev/mem access is
// implemented in C for the Linux ONUs.
func RegRead(addr uint32) (uint32, error) { return 0, ErrNotSupported }

// RegWrite is unavailable without cgo.
func RegWrite(addr, val uint32) error { return ErrNotSupported }
