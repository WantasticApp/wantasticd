//go:build !windows && !darwin

package device

// Linux shares LANs with kernel forwarding and NAT (Windows and macOS: see
// exitnode_share_windows.go and local_access_darwin.go).
func (d *Device) enableLocalAccessOS(tunName string, routes, sources []string) error {
	return enableLocalAccessSharingOS(tunName, routes, sources)
}

func (d *Device) disableLocalAccessOS(tunName string, routes, sources []string) error {
	return disableLocalAccessSharingOS(tunName, routes, sources)
}
