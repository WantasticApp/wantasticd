package device

import (
	"log"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"wantastic-agent/internal/device/wireguard-go/tun"
	"wantastic-agent/internal/exitnode"
)

// exitGuard enforces the exit-node opt-in on the receive path: a peer can only
// get internet-bound packets forwarded by this host when exit-node is on
// here. Tenant/overlay, LAN (private) and own-address traffic is never
// touched, so device<->peer reachability cannot be affected.
type exitGuard struct {
	allow  atomic.Bool
	tenant atomic.Pointer[[]netip.Prefix]
	// directPath consults the P2P client's immutable path index. The exit
	// device must reject internet traffic arriving over the hub relay.
	directPath atomic.Pointer[func(netip.Addr) bool]

	// users: overlay source -> last seen (unix seconds).
	users    sync.Map
	onNew    atomic.Pointer[func(netip.Addr)]
	lastDrop atomic.Int64
	dropped  atomic.Uint64

	// ux, when set, carries exit traffic instead of the OS (Windows).
	ux  atomic.Pointer[userspaceExit]
	ux6 atomic.Pointer[userspaceExit]

	// lanUX, when set, carries peers' traffic to this host's shared LANs
	// (local access on Windows): packets from lanSources to lanRoutes.
	lanMu      sync.Mutex
	lanUX      atomic.Pointer[userspaceExit]
	lanRoutes  atomic.Pointer[[]netip.Prefix]
	lanSources atomic.Pointer[[]netip.Prefix]
}

// setLAN installs (ux nil: removes) the local-access forwarder and returns
// the previous one for the caller to close.
func (g *exitGuard) setLAN(ux *userspaceExit, routes, sources []netip.Prefix) *userspaceExit {
	g.lanMu.Lock()
	defer g.lanMu.Unlock()
	g.lanRoutes.Store(&routes)
	g.lanSources.Store(&sources)
	return g.lanUX.Swap(ux)
}

// lanBound reports whether pkt goes from the overlay to a shared LAN.
func (g *exitGuard) lanBound(pkt []byte) bool {
	routes, sources := g.lanRoutes.Load(), g.lanSources.Load()
	if routes == nil || sources == nil {
		return false
	}
	src, dst, ok := exitnode.PacketAddrs(pkt)
	if !ok {
		return false
	}
	return prefixesContain(*sources, src) && prefixesContain(*routes, dst)
}

func prefixesContain(ps []netip.Prefix, a netip.Addr) bool {
	for _, p := range ps {
		if p.Contains(a) {
			return true
		}
	}
	return false
}

func newExitGuard() *exitGuard { return &exitGuard{} }

func (g *exitGuard) setTenant(addrs []netip.Prefix, allowed []string) {
	var ps []netip.Prefix
	for _, a := range addrs {
		ps = append(ps, a.Masked())
	}
	for _, s := range allowed {
		if p, err := netip.ParsePrefix(s); err == nil && p.Bits() > 0 {
			ps = append(ps, p.Masked())
		}
	}
	g.tenant.Store(&ps)
}

// exitBound reports whether pkt is headed for the internet rather than the
// tenant, a LAN or this host: the only traffic exit-node sharing carries.
func (g *exitGuard) exitBound(pkt []byte) bool {
	_, dst, ok := exitnode.PacketAddrs(pkt)
	if !ok || !exitnode.IsInternet(dst) {
		return false
	}
	if t := g.tenant.Load(); t != nil {
		for _, p := range *t {
			if p.Contains(dst) {
				return false
			}
		}
	}
	return true
}

// forwardable reports whether a packet written toward the host may pass;
// now is the time in Unix seconds.
func (g *exitGuard) forwardable(pkt []byte, now int64) bool {
	return g.forwardableAt(pkt, &now)
}

// forwardableAt is forwardable with the clock read only when needed: *now
// is the time in Unix seconds, or 0 until an internet-bound packet asks for
// it (then it is filled in). Tenant, LAN and own-address packets, nearly
// all of them, never read the clock.
func (g *exitGuard) forwardableAt(pkt []byte, nowp *int64) bool {
	src, dst, ok := exitnode.PacketAddrs(pkt)
	if !ok {
		return true
	}
	peer, exitAlias := exitnode.ExitPeerIPv4(src)
	if !exitnode.IsInternet(dst) {
		return !exitAlias
	}
	if t := g.tenant.Load(); t != nil {
		for _, p := range *t {
			if p.Contains(dst) {
				return !exitAlias
			}
		}
	}
	if *nowp == 0 {
		*nowp = time.Now().Unix()
	}
	now := *nowp
	if !g.allow.Load() {
		g.dropped.Add(1)
		if last := g.lastDrop.Load(); now-last >= 30 && g.lastDrop.CompareAndSwap(last, now) {
			log.Printf("[EXIT] Refused internet-bound traffic from peer %s to %s: exit-node is off on this device", src, dst)
		}
		return false
	}
	if exitAlias {
		src = peer
	}
	check := g.directPath.Load()
	if check == nil || !(*check)(src) {
		g.dropped.Add(1)
		if last := g.lastDrop.Load(); now-last >= 30 && g.lastDrop.CompareAndSwap(last, now) {
			log.Printf("[EXIT] Refused internet-bound traffic from peer %s to %s: direct P2P path is unavailable", src, dst)
		}
		return false
	}
	if v, ok := g.users.Load(src); ok {
		ts := v.(*atomic.Int64)
		if prev := ts.Load(); prev != now {
			ts.Store(now)
			if now-prev > 600 {
				g.announce(src)
			}
		}
		return true
	}
	ts := &atomic.Int64{}
	ts.Store(now)
	if _, loaded := g.users.LoadOrStore(src, ts); !loaded {
		g.announce(src)
	}
	return true
}

func (g *exitGuard) announce(src netip.Addr) {
	if fn := g.onNew.Load(); fn != nil {
		go (*fn)(src)
	}
}

// recentUsers lists sources seen within window.
func (g *exitGuard) recentUsers(window time.Duration) map[netip.Addr]time.Time {
	out := map[netip.Addr]time.Time{}
	cutoff := time.Now().Add(-window).Unix()
	g.users.Range(func(k, v any) bool {
		if ts := v.(*atomic.Int64).Load(); ts >= cutoff {
			out[k.(netip.Addr)] = time.Unix(ts, 0)
		}
		return true
	})
	return out
}

func (g *exitGuard) resetUsers() {
	g.users.Range(func(k, _ any) bool { g.users.Delete(k); return true })
}

// exitGuardTUN wraps the native TUN; only Write (WireGuard -> host) filters.
type exitGuardTUN struct {
	tun.Device
	guard *exitGuard
}

func (t *exitGuardTUN) Write(bufs [][]byte, offset int) (int, error) {
	var now int64 // read once, and only for internet-bound packets
	ux := t.guard.ux.Load()
	ux6 := t.guard.ux6.Load()
	lan := t.guard.lanUX.Load()
	keep := bufs
	filtered := false
	for i, b := range bufs {
		pass := len(b) <= offset
		forwarder := ux
		if !pass && forwarder == nil && b[offset]>>4 == 6 {
			forwarder = ux6
		}
		if !pass && lan != nil && t.guard.lanBound(b[offset:]) {
			// Local access: the host does not route; the forwarder does.
			lan.inject(b[offset:])
		} else if !pass && forwarder != nil && t.guard.exitBound(b[offset:]) {
			// The userspace exit carries it (or the guard refuses it); the
			// OS has no NAT to do anything useful with it.
			if t.guard.forwardableAt(b[offset:], &now) {
				forwarder.inject(b[offset:])
			}
		} else if !pass {
			pass = t.guard.forwardableAt(b[offset:], &now)
		}
		if pass {
			if filtered {
				keep = append(keep, b)
			}
			continue
		}
		if !filtered {
			filtered = true
			keep = append(make([][]byte, 0, len(bufs)), bufs[:i]...)
		}
	}
	if len(keep) == 0 {
		return len(bufs), nil
	}
	if _, err := t.Device.Write(keep, offset); err != nil {
		return 0, err
	}
	return len(bufs), nil
}
