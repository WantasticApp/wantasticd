package device

import (
	"net/netip"
	"runtime"
	"testing"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/netctl"
)

// refusingCtl is a netctl.Controller that fails the test on any call: link,
// address, route, firewall (iptables) or forwarding (/proc) changes.
type refusingCtl struct{ t *testing.T }

func (c refusingCtl) refuse(what string) error {
	c.t.Errorf("embedded mode reached netctl: %s", what)
	return errEmbeddedExec
}

func (c refusingCtl) LinkSetUp(string) error             { return c.refuse("LinkSetUp") }
func (c refusingCtl) LinkSetDown(string) error           { return c.refuse("LinkSetDown") }
func (c refusingCtl) LinkSetMTU(string, int) error       { return c.refuse("LinkSetMTU") }
func (c refusingCtl) AddrAdd(string, netip.Prefix) error { return c.refuse("AddrAdd") }
func (c refusingCtl) AddrDel(string, netip.Prefix) error { return c.refuse("AddrDel") }
func (c refusingCtl) RouteReplace(string, netip.Prefix) error {
	return c.refuse("RouteReplace")
}
func (c refusingCtl) RouteDel(string, netip.Prefix) error { return c.refuse("RouteDel") }
func (c refusingCtl) RouteGetDefault() (string, netip.Addr, error) {
	return "", netip.Addr{}, c.refuse("RouteGetDefault")
}
func (c refusingCtl) WiFiGetCapabilities(string) (*netctl.WiFiCapabilities, error) {
	return nil, c.refuse("WiFiGetCapabilities")
}
func (c refusingCtl) WiFiGetStations(string) ([]netctl.WiFiStationInfo, error) {
	return nil, c.refuse("WiFiGetStations")
}
func (c refusingCtl) FirewallEnsureRule(netctl.FirewallRule) error {
	return c.refuse("FirewallEnsureRule")
}
func (c refusingCtl) FirewallDeleteRule(netctl.FirewallRule) error {
	return c.refuse("FirewallDeleteRule")
}
func (c refusingCtl) TenantFirewallSet([]netctl.TenantFirewallRule) error {
	return c.refuse("TenantFirewallSet")
}
func (c refusingCtl) TenantFirewallClear([]netctl.TenantFirewallRule) error {
	return c.refuse("TenantFirewallClear")
}
func (c refusingCtl) IPForwardingSet(bool) error { return c.refuse("IPForwardingSet") }
func (c refusingCtl) Close() error               { return c.refuse("Close") }

// TestEmbeddedLocalAccessRunsNothing checks that local access in embedded
// mode (the app hosts; Android is linux to the build) shares LANs through
// the userspace forwarder and never reaches the OS's kernel sharing: no
// iptables rule, no /proc forwarding write, no netctl call at all. Embedded
// mode is switched on directly rather than through EnableEmbedded, so this
// runs on every GOOS the package builds for, linux included.
func TestEmbeddedLocalAccessRunsNothing(t *testing.T) {
	var sharing []string
	oldEnable, oldDisable, oldCtl := enableLocalAccessSharing, disableLocalAccessSharing, ctl
	enableLocalAccessSharing = func(string, []string, []string) error {
		sharing = append(sharing, "enable")
		return nil
	}
	disableLocalAccessSharing = func(string, []string, []string) error {
		sharing = append(sharing, "disable")
		return nil
	}
	ctl = refusingCtl{t}
	t.Cleanup(func() { enableLocalAccessSharing, disableLocalAccessSharing, ctl = oldEnable, oldDisable, oldCtl })

	if !embedded.CompareAndSwap(nil, newEmbeddedHost(-1, nil)) {
		t.Fatal("embedded mode is already on")
	}
	t.Cleanup(func() { embedded.Store(nil) })

	d := &Device{config: &config.Config{Interface: config.Interface{MTU: 1420}}, exitGuard: newExitGuard()}
	routes, sources := []string{"192.168.77.0/24"}, []string{"10.99.0.0/24"}
	toLAN := exitTestPacket([4]byte{10, 99, 0, 5}, [4]byte{192, 168, 77, 10})
	if err := d.enableLocalAccessOS("wt0", routes, sources); err != nil {
		t.Fatal(err)
	}
	if d.exitGuard.lanUX.Load() == nil || !d.exitGuard.lanBound(toLAN) {
		t.Fatal("embedded local access did not install the userspace forwarder")
	}
	if err := d.disableLocalAccessOS("wt0", routes, sources); err != nil {
		t.Fatal(err)
	}
	if d.exitGuard.lanUX.Load() != nil || d.exitGuard.lanBound(toLAN) {
		t.Fatal("the userspace forwarder outlived local access")
	}
	if len(sharing) > 0 {
		t.Fatalf("embedded local access ran the OS's kernel sharing: %v", sharing)
	}

	// Outside embedded mode the same calls reach the kernel sharing the test
	// replaced (Windows always forwards in userspace), so the seam above is
	// the live path and not a copy of it.
	embedded.Store(nil)
	if runtime.GOOS == "windows" {
		return
	}
	_ = d.enableLocalAccessOS("wt0", routes, sources)
	_ = d.disableLocalAccessOS("wt0", routes, sources)
	if len(sharing) != 2 || sharing[0] != "enable" || sharing[1] != "disable" {
		t.Fatalf("outside embedded mode: kernel sharing calls %v", sharing)
	}
}
