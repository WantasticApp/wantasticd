//go:build !windows && !darwin

package device

// Linux shares LANs with kernel forwarding and NAT (Windows and macOS: see
// exitnode_share_windows.go and local_access_darwin.go). Embedded in the
// Android app, which may run no command and write no kernel setting, it
// shares them through the userspace forwarder instead
// (embedded_local_access.go).
func (d *Device) enableLocalAccessOS(tunName string, routes, sources []string) error {
	if Embedded() {
		return d.enableEmbeddedLocalAccess(routes, sources)
	}
	return enableLocalAccessSharing(tunName, routes, sources)
}

func (d *Device) disableLocalAccessOS(tunName string, routes, sources []string) error {
	if Embedded() {
		d.disableEmbeddedLocalAccess()
		return nil
	}
	return disableLocalAccessSharing(tunName, routes, sources)
}
