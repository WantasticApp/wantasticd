//go:build darwin && !ios

package platforms

// appleOSLabel names the OS in Device.DeviceInfo.Description.
const appleOSLabel = "macOS"

// appleModelName is the model name when the hardware overview gave none.
func appleModelName(string) string { return "Mac" }
