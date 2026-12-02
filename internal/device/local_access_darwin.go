//go:build darwin

package device

// The macOS daemon has no local-access sharing (see exitnode_share_darwin.go).
// Embedded in the app extension it shares LANs like Windows does, through
// the userspace forwarder (embedded_local_access.go).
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
