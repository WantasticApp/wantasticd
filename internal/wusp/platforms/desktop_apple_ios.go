//go:build ios

package platforms

import "strings"

// On iOS the core runs in a packet tunnel extension: the Apple probe reads
// only what needs no subprocess (sysctl, interface ioctls, the interface
// MIB), as in the macOS extension, and names the OS and model for iOS.

// appleOSLabel names the OS in Device.DeviceInfo.Description.
const appleOSLabel = "iOS"

// appleModelName is the device family of hw.machine ("iPhone15,2" ->
// "iPhone", "iPad13,4" -> "iPad").
func appleModelName(machine string) string {
	if i := strings.IndexAny(machine, "0123456789"); i > 0 {
		return machine[:i]
	}
	return "iPhone"
}
