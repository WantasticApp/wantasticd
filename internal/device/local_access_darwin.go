//go:build darwin

package device

import (
	"fmt"
	"log"
)

// The macOS daemon has no local-access sharing (see exitnode_share_darwin.go).
// Embedded in the app extension it shares LANs like Windows does: peers'
// packets to this Mac's LANs land in the userspace forwarder, which re-opens
// each flow from the extension's own sockets (pings through an unprivileged
// ICMP socket), and replies return to the peer through WireGuard. Only
// packets from the overlay to the shared LAN subnets are taken.
func (d *Device) enableLocalAccessOS(tunName string, routes, sources []string) error {
	if !Embedded() {
		return enableLocalAccessSharingOS(tunName, routes, sources)
	}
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
	log.Printf("[LAN] Sharing %v with the network through the extension's sockets", routes)
	return nil
}

func (d *Device) disableLocalAccessOS(tunName string, routes, sources []string) error {
	if old := d.exitGuard.setLAN(nil, nil, nil); old != nil {
		old.close()
	}
	return disableLocalAccessSharingOS(tunName, routes, sources)
}
