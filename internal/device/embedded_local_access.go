package device

import (
	"fmt"
	"log"
)

// The OS's kernel sharing for local access (Linux and Android: IPv4
// forwarding in /proc and iptables mark and NAT rules), held in variables
// so a test on any GOOS can check that embedded mode never reaches it.
var (
	enableLocalAccessSharing  = enableLocalAccessSharingOS
	disableLocalAccessSharing = disableLocalAccessSharingOS
)

// enableEmbeddedLocalAccess shares this device's LANs inside an app's
// tunnel host (macOS, iOS, Android), which may run no command and write no
// kernel setting. It works like Windows: peers' packets to the shared LANs
// land in the userspace forwarder, which re-opens each flow from the core's
// own sockets (protected on Android; pings through an unprivileged ICMP
// socket), and replies return to the peer through WireGuard. Only packets
// from the overlay (sources) to the shared LAN subnets (routes) are taken.
func (d *Device) enableEmbeddedLocalAccess(routes, sources []string) error {
	lan, err := parsePrefixes(routes)
	if err != nil {
		return err
	}
	src, err := parsePrefixes(sources)
	if err != nil {
		return err
	}
	ux, err := newUserspaceExit(d.config.Interface.MTU, d.injectOutbound)
	if err != nil {
		return fmt.Errorf("local access forwarder: %w", err)
	}
	if old := d.exitGuard.setLAN(ux, lan, src); old != nil {
		old.close()
	}
	log.Printf("[LAN] Sharing %v with the network through the app's sockets", routes)
	return nil
}

// disableEmbeddedLocalAccess stops the userspace forwarder of
// enableEmbeddedLocalAccess.
func (d *Device) disableEmbeddedLocalAccess() {
	if old := d.exitGuard.setLAN(nil, nil, nil); old != nil {
		old.close()
	}
}
