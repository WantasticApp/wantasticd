package device

import (
	"errors"
	"fmt"
	"log"
	"net/netip"
	"runtime"
	"sort"
	"sync"
	"sync/atomic"

	"wantastic-agent/internal/device/wireguard-go/conn"
	wgdevice "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/exitnode"
	"wantastic-agent/internal/platform/sockprotect"
)

// Embedded mode: the engine runs inside an app's tunnel host (the macOS and
// iOS packet tunnel provider, the Android VpnService) that owns the TUN and
// applies addresses, routes and DNS itself. The device then never creates or
// configures an interface and never runs route, firewall or DNS commands; it
// records the routes it would have installed, and the host reads them back
// through NetworkSettings. Only darwin, ios and android can switch it on
// (EnableEmbedded); elsewhere Embedded is always false.

func init() {
	// Every WireGuard socket, the rebinds of NetworkChanged included, is
	// handed to the host's protect hook before it binds (a no-op without
	// one; docs/embed-core-contract.md §6).
	conn.AddControlFn(sockprotect.Control)
	// So are the sockets P2P NAT classification opens itself (the Rung 3b
	// allocation sample and the egress check), which must leave on the
	// physical network like the WireGuard socket they are compared with.
	wgdevice.SetP2PSocketControl(sockprotect.Control)
}

// NetworkSettings is what the host of an embedded engine applies to its
// tunnel interface (docs/embed-core-contract.md §8).
type NetworkSettings struct {
	Addresses      []string `json:"addresses"`
	MTU            int      `json:"mtu"`
	IncludedRoutes []string `json:"included_routes"`
	ExcludedRoutes []string `json:"excluded_routes"`
	// DefaultRoute is set while an exit node carries this device's internet
	// traffic (the 0.0.0.0/1 + 128.0.0.0/1 split routes of exit-node mode).
	DefaultRoute        bool     `json:"default_route"`
	DNSServers          []string `json:"dns_servers"`
	DNSMatchDomains     []string `json:"dns_match_domains"`
	TunnelRemoteAddress string   `json:"tunnel_remote_address"`
}

// splitDNSHost reports whether the embedded host applies split DNS: the
// macOS and iOS app (App Store guideline 5.4). Android keeps the configured
// DNS unchanged (its VpnService has no match-domain list).
func splitDNSHost() bool { return runtime.GOOS == "darwin" || runtime.GOOS == "ios" }

// embeddedHost is the embedded-mode state: the host's TUN fd and the routes
// recorded in place of route commands.
type embeddedHost struct {
	// onChange is called after the recorded routes changed. It must not block.
	onChange func()

	tunMu sync.Mutex
	// tunFD is the fd a tunnel start opens (a duplicate of): the one given
	// to EnableEmbedded or the last one given to SetEmbeddedTUN; -1 while
	// the host has not handed one over.
	tunFD int
	// ownFD is set when tunFD came through SetEmbeddedTUN: the core closes it.
	ownFD bool
	// swap is set when the TUN may change under a running tunnel (started
	// with fd -1, or Android): tunnels then run on a swapTUN.
	swap bool
	// active is the running tunnel's swapTUN, nil when none runs.
	active *swapTUN

	mu sync.Mutex
	// routes are the tunnel routes addRouteOS would have installed: the
	// server's AllowedIPs, P2P peers and tenant local-access routes.
	routes map[netip.Prefix]struct{}
	// exit are the exit-node client routes (see recordExitCmd).
	exit map[netip.Prefix]exitnode.RouteKind

	// pings are the open DialTunnelPing connections awaiting replies.
	pings tunnelPings

	// dev is the device whose tunnel last started on this host.
	dev atomic.Pointer[Device]
}

var embedded atomic.Pointer[embeddedHost]

// errEmbeddedExec is returned for any command the exit-node engine tries to
// run in embedded mode other than the route changes it records.
var errEmbeddedExec = errors.New("not available inside the app's tunnel host")

// Embedded reports whether the engine runs embedded in an app extension.
func Embedded() bool { return embedded.Load() != nil }

// EmbeddedWireGuard returns the WireGuard device of the embedded tunnel, or
// nil outside embedded mode or before a tunnel started. Diagnostics and the
// memory soak (internal/embedcore) read peer counts and add peers through it.
func EmbeddedWireGuard() *wgdevice.Device {
	h := embedded.Load()
	if h == nil {
		return nil
	}
	d := h.dev.Load()
	if d == nil {
		return nil
	}
	return d.wg.Load()
}

func newEmbeddedHost(tunFD int, onChange func()) *embeddedHost {
	return &embeddedHost{
		tunFD:    tunFD,
		onChange: onChange,
		routes:   map[netip.Prefix]struct{}{},
		exit:     map[netip.Prefix]exitnode.RouteKind{},
	}
}

func (h *embeddedHost) changed() {
	if h.onChange != nil {
		h.onChange()
	}
}

// reset forgets every recorded route; a new tunnel starts from none.
func (h *embeddedHost) reset() {
	h.mu.Lock()
	had := len(h.routes) > 0 || len(h.exit) > 0
	h.routes = map[netip.Prefix]struct{}{}
	h.exit = map[netip.Prefix]exitnode.RouteKind{}
	h.mu.Unlock()
	if had {
		h.changed()
	}
}

func (h *embeddedHost) addRoute(p netip.Prefix) {
	p = p.Masked()
	h.mu.Lock()
	_, had := h.routes[p]
	h.routes[p] = struct{}{}
	h.mu.Unlock()
	if !had {
		h.changed()
	}
}

func (h *embeddedHost) removeRoute(p netip.Prefix) {
	p = p.Masked()
	h.mu.Lock()
	_, had := h.routes[p]
	delete(h.routes, p)
	h.mu.Unlock()
	if had {
		h.changed()
	}
}

// embeddedUplink stands for the physical uplink in the default route the
// exit-node engine asks for. The extension cannot read the routing table,
// and routes excluded from the tunnel leave through whatever uplink the
// system uses, so the name only marks bypass routes in recordExitCmd.
const embeddedUplink = "embedded-uplink"

// exitHost is the host the exit-node engine acts on: the real machine, or in
// embedded mode the embedded host, which takes its routes as network
// settings (exitnode.RouteSink) and runs nothing.
func (d *Device) exitHost() exitnode.Host {
	if h := embedded.Load(); h != nil {
		return exitnode.Host{
			// The engine plans for darwin (split default, IPv6 reject
			// routes, no kernel NAT) on every platform; the routes reach the
			// host through Routes, and the recorder answers the default
			// route lookup.
			OS:        "darwin",
			Routes:    h,
			Run:       h.recordExitCmd,
			ReadFile:  func(string) ([]byte, error) { return nil, errEmbeddedExec },
			WriteFile: func(string, []byte) error { return errEmbeddedExec },
			Exists:    func(string) bool { return false },
		}
	}
	return exitnode.SystemHost(runtime.GOOS)
}

// AddRoute records an exit-node client route (exitnode.RouteSink): through
// the tunnel, pinned to the uplink or rejected.
func (h *embeddedHost) AddRoute(dst netip.Prefix, kind exitnode.RouteKind) {
	dst = dst.Masked()
	h.mu.Lock()
	old, had := h.exit[dst]
	h.exit[dst] = kind
	h.mu.Unlock()
	if !had || old != kind {
		h.changed()
	}
}

// DeleteRoute forgets an exit-node client route (exitnode.RouteSink).
func (h *embeddedHost) DeleteRoute(dst netip.Prefix) {
	dst = dst.Masked()
	h.mu.Lock()
	_, had := h.exit[dst]
	delete(h.exit, dst)
	h.mu.Unlock()
	if had {
		h.changed()
	}
}

// recordExitCmd stands in for /sbin/route. "get default" reports
// embeddedUplink; "add"/"delete" record the route by kind as AddRoute and
// DeleteRoute do: through the tunnel ("-interface <tun>"), pinned to the
// uplink (a gateway, or "-interface embedded-uplink") or rejected
// ("-reject"). Anything else fails. The exit engine sends its routes through
// RouteSink; route commands come only from older callers and tests.
func (h *embeddedHost) recordExitCmd(c exitnode.Cmd) ([]byte, error) {
	a := c.Args
	if c.Name != "/sbin/route" || len(a) < 3 || a[0] != "-n" {
		return nil, fmt.Errorf("%s: %w", c, errEmbeddedExec)
	}
	if a[1] == "get" && a[2] == "default" {
		return []byte("   route to: default\ndestination: default\n  interface: " + embeddedUplink + "\n"), nil
	}
	if (a[1] != "add" && a[1] != "delete") || len(a) < 4 {
		return nil, fmt.Errorf("%s: %w", c, errEmbeddedExec)
	}
	dst, err := netip.ParsePrefix(a[3])
	if err != nil {
		return nil, fmt.Errorf("%s: %w", c, err)
	}
	dst = dst.Masked()
	rest := a[4:]
	kind := exitnode.RouteBypass
	switch {
	case len(rest) > 0 && rest[len(rest)-1] == "-reject":
		kind = exitnode.RouteReject
	case len(rest) == 2 && rest[0] == "-interface" && rest[1] != embeddedUplink:
		kind = exitnode.RouteTunnel
	}
	if a[1] == "add" {
		h.AddRoute(dst, kind)
	} else {
		h.DeleteRoute(dst)
	}
	return nil, nil
}

// networkChangeMu serialises NetworkChanged: a burst of path updates must
// not reopen the sockets concurrently.
var networkChangeMu sync.Mutex

// NetworkChanged reacts to a change of the host's network path (the request
// op "network.changed", sent by the macOS extension from NWPathMonitor and by
// the Android service from ConnectivityManager). P2P always gathers and
// registers its candidates and clears its retry backoff at once. Only when
// the host really moved to another network does it also:
//   - reopen the WireGuard sockets, so the IPv6 socket follows the new
//     uplink (on macOS it is pinned to an interface and a source address)
//     and the hub link goes back to UDP (a TCP fallback chosen on the old
//     path would otherwise hold until its next UDP probe, minutes away);
//   - send every peer with a session a keepalive, so the hub learns the new
//     address now;
//   - map the WireGuard port on the new router (restartPortMapping);
//   - and return direct paths to the relay and punch them again
//     (P2PClient.NetworkChanged).
//
// Why the order: the host reports far more path updates than moves (macOS
// on every interface flag or temporary IPv6 address, Android on every
// net_handle callback, the wake from Doze). Rebinding on each one dropped
// in-flight packets, restarted the hub link's UDP probe and, before the
// P2P client could say nothing had moved, cost every direct path its
// sockets. So the P2P client decides first, without sending anything
// (CandidatesMoved: its interface candidates on other networks, IPv6
// compared by /64), and a non-move costs one Register (and, on macOS, a
// check that the IPv6 socket's pinned source is still on its interface;
// conn.repinIPv6Source). A wake from Doze goes through WokeFromSleep,
// which adds keepalives and an epoch without reopening anything. Android
// is the exception that needs no candidate change: its sockets are bound
// to a network handle, and a new handle invalidates them even when the
// addresses are the same, so a changed net_handle always counts as a move.
// Without a P2P client there is nothing to decide with, and every change
// reopens the sockets as before. If the candidates moved between the check
// and the registration, the sockets are reopened after it.
func (d *Device) NetworkChanged() error {
	networkChangeMu.Lock()
	defer networkChangeMu.Unlock()
	wd := d.wg.Load()
	if wd == nil {
		return nil // not connected
	}
	_, err := d.networkChangedLocked(wd)
	return err
}

// networkChangedLocked is NetworkChanged under networkChangeMu; it reports
// whether the sockets were reopened.
func (d *Device) networkChangedLocked(wd *wgdevice.Device) (rebound bool, err error) {
	client := wd.GetP2PClient()
	moved := client == nil || client.CandidatesMoved() || sockprotect.Network() != d.boundNetwork.Load()
	if moved {
		if err := d.rebindForMove(wd); err != nil {
			return false, err
		}
	} else {
		// No reopen, so no new IPv6 source pin (macOS): re-pin here if the
		// pinned address left the interface. P2P's Register below also
		// moves it to an announced address.
		wd.RefreshIPv6Source(nil)
	}
	if client != nil && client.NetworkChanged() && !moved {
		return true, d.rebindForMove(wd)
	}
	return moved, nil
}

// WokeFromSleep handles a wake from a long sleep (Android Doze; the host's
// power.changed): what network.changed does, and then, even when nothing
// moved and the sockets stay open, a keepalive to every peer with a session
// and a new P2P epoch. NAT mappings expire during a long sleep while the
// addresses, candidates and net_handle stay the same: the keepalives let the
// hub and direct peers learn the new mappings now, and the epoch punches
// again with a fresh budget (unless the network change already started
// one). A move still reopens the sockets as in NetworkChanged.
func (d *Device) WokeFromSleep() error {
	networkChangeMu.Lock()
	defer networkChangeMu.Unlock()
	wd := d.wg.Load()
	if wd == nil {
		return nil // not connected
	}
	client := wd.GetP2PClient()
	epoch := client.Epoch()
	rebound, err := d.networkChangedLocked(wd)
	if err != nil {
		return err
	}
	if !rebound {
		wd.SendKeepalivesToPeersWithCurrentKeypair() // rebindForMove sent them
	}
	client.StartEpochSince(epoch, "woke from doze")
	return nil
}

// rebindForMove is the part of NetworkChanged only a real move needs: the
// sockets reopened on the new network, keepalives and a new port mapping.
func (d *Device) rebindForMove(wd *wgdevice.Device) error {
	if d.bind != nil {
		d.bind.pathChanged()
	}
	if err := wd.BindUpdate(); err != nil {
		// The port may be taken by now; any port beats none (BindUpdate
		// falls back to a new one after a failure).
		log.Printf("Network changed: reopening the WireGuard sockets: %v; trying a new port", err)
		if err := wd.BindUpdate(); err != nil {
			return fmt.Errorf("reopen the WireGuard sockets: %w", err)
		}
	}
	d.boundNetwork.Store(sockprotect.Network())
	// Into or out of an IPv6-only network: the hub's NAT64 address changes
	// (nat64.go), and with it the route the host keeps out of the tunnel.
	if moved, err := d.repointHub(wd); err != nil {
		log.Printf("Network changed: %v", err)
	} else if moved {
		if h := embedded.Load(); h != nil {
			h.changed()
		}
	}
	wd.SendKeepalivesToPeersWithCurrentKeypair()
	// After BindUpdate: the port may have changed.
	d.restartPortMapping(wd)
	return nil
}

// NetworkSettings returns what the host of an embedded engine applies: the
// configured addresses, MTU and DNS, the tunnel routes recorded so far, and
// the hub endpoint excluded from the tunnel. Outside embedded mode only the
// configured part is filled in.
func (d *Device) NetworkSettings() NetworkSettings {
	s := NetworkSettings{
		Addresses:       []string{},
		IncludedRoutes:  []string{},
		ExcludedRoutes:  []string{},
		DNSServers:      []string{},
		DNSMatchDomains: []string{},
	}
	if d == nil || d.config == nil {
		return s
	}
	// A tunnel start lowers the MTU to fit the link to the hub under d.mu;
	// the host asks from its own thread at any time.
	d.mu.RLock()
	cfg := d.config
	s.MTU = cfg.Interface.MTU
	for _, a := range cfg.Interface.Addresses {
		s.Addresses = append(s.Addresses, a.String())
	}
	dns := append([]string(nil), cfg.Interface.DNS...)
	allowed := append([]string(nil), cfg.Server.AllowedIPs...)
	endpoint := d.hubEndpointLocked()
	d.mu.RUnlock()
	if embedded.Load() != nil && splitDNSHost() {
		// The macOS and iOS app: only the account's names go to the hub.
		s.DNSServers, s.DNSMatchDomains = splitTenantDNS(parseDNSAddrs(dns), allowed)
	} else {
		for _, a := range parseDNSAddrs(dns) {
			s.DNSServers = append(s.DNSServers, a.String())
		}
	}

	var included, excluded []netip.Prefix
	// The tunnel's own UDP to the hub never goes into the tunnel.
	if a, err := netip.ParseAddr(endpoint); err == nil {
		a = a.Unmap()
		s.TunnelRemoteAddress = a.String()
		excluded = append(excluded, netip.PrefixFrom(a, a.BitLen()))
	}
	if h := embedded.Load(); h != nil {
		h.mu.Lock()
		for p := range h.routes {
			included = append(included, p)
		}
		for p, kind := range h.exit {
			switch kind {
			case exitnode.RouteTunnel:
				if p.Addr().Is4() && p.Bits() == 1 {
					s.DefaultRoute = true // 0.0.0.0/1 + 128.0.0.0/1
				} else {
					included = append(included, p)
				}
			case exitnode.RouteBypass:
				excluded = append(excluded, p)
			case exitnode.RouteReject:
				// Global IPv6 halves: into the tunnel, where no peer owns
				// them and WireGuard drops them (as on Windows), so IPv6
				// cannot leak around an IPv4-only exit.
				included = append(included, p)
			}
		}
		h.mu.Unlock()
	}
	s.IncludedRoutes = prefixStrings(withoutCovered(included, excluded))
	s.ExcludedRoutes = prefixStrings(excluded)
	return s
}

// withoutCovered drops each included route that another, wider included
// route already covers (a P2P peer's /32 inside the tenant prefix), so a new
// peer does not change the settings the host applies. A route that overlaps
// an excluded one is kept: there the more specific route decides.
func withoutCovered(included, excluded []netip.Prefix) []netip.Prefix {
	out := make([]netip.Prefix, 0, len(included))
	for _, p := range included {
		if !coveredByWider(p, included) || overlapsAny(p, excluded) {
			out = append(out, p)
		}
	}
	return out
}

func coveredByWider(p netip.Prefix, ps []netip.Prefix) bool {
	for _, q := range ps {
		if q.Bits() < p.Bits() && q.Addr().Is4() == p.Addr().Is4() && q.Contains(p.Addr()) {
			return true
		}
	}
	return false
}

func overlapsAny(p netip.Prefix, ps []netip.Prefix) bool {
	for _, q := range ps {
		if q.Overlaps(p) {
			return true
		}
	}
	return false
}

// prefixStrings sorts and dedupes prefixes (IPv4 first) as strings.
func prefixStrings(ps []netip.Prefix) []string {
	sort.Slice(ps, func(i, j int) bool {
		if c := ps[i].Addr().Compare(ps[j].Addr()); c != 0 {
			return c < 0
		}
		return ps[i].Bits() < ps[j].Bits()
	})
	out := make([]string, 0, len(ps))
	for i, p := range ps {
		if i > 0 && p == ps[i-1] {
			continue
		}
		out = append(out, p.String())
	}
	return out
}

// P2PDiagnostics returns the P2P client's state for the host's diagnostics,
// or nil when no tunnel (or no P2P client) runs.
func (d *Device) P2PDiagnostics() *wgdevice.P2PDiagnostics {
	if d == nil {
		return nil
	}
	wd := d.wg.Load()
	if wd == nil {
		return nil
	}
	client := wd.GetP2PClient()
	if client == nil {
		return nil
	}
	diag := client.Diagnostics()
	return &diag
}
