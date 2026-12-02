// Package sockprotect keeps the core's own sockets out of its tunnel. On
// Android the VPN interface captures every socket of the app, the core's
// WireGuard, hub, STUN and P2P sockets included, unless each one is handed
// to VpnService.protect() before it binds or connects. The host installs a
// hook with SetHook; every socket constructor the core uses calls it
// synchronously with the raw fd (docs/embed-core-contract.md §6).
//
// With no hook installed (the desktop daemon, macOS and iOS, where the
// system keeps a tunnel provider's own sockets out of its tunnel) every
// function here is a plain pass-through.
package sockprotect

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// ControlFunc is the signature of net.Dialer.Control and
// net.ListenConfig.Control.
type ControlFunc func(network, address string, c syscall.RawConn) error

var (
	hook atomic.Pointer[func(fd int) error]
	// network is the host's handle of the network sockets are bound to
	// (Android: Network.getNetworkHandle()); 0 is none.
	network atomic.Int64
	// dnsServers resolve the core's own names (hub, LB, STUN, console) on
	// the underlying network, never through the tunnel's resolver.
	dnsServers atomic.Pointer[[]netip.AddrPort]
	dnsNext    atomic.Uint32

	defaultsOnce sync.Once
)

// SetHook installs (nil: removes) the function called with the raw fd of
// every socket the core creates, before bind or connect. An error fails
// that socket. The first non-nil hook also routes the process's default
// HTTP transport and resolver through the protected dialer (see
// installDefaults), so library code that uses them is covered too.
func SetHook(fn func(fd int) error) {
	if fn == nil {
		hook.Store(nil)
		return
	}
	hook.Store(&fn)
	defaultsOnce.Do(installDefaults)
}

// Enabled reports whether a hook is installed.
func Enabled() bool { return hook.Load() != nil }

// Protect hands fd to the hook. Use it for sockets made with unix.Socket or
// syscall.Socket directly; net sockets go through Control.
func Protect(fd int) error {
	fn := hook.Load()
	if fn == nil {
		return nil
	}
	if err := (*fn)(fd); err != nil {
		return fmt.Errorf("protect socket: %w", err)
	}
	return nil
}

// ProtectConn hands the socket under c to the hook. It is for sockets a
// library opens with no Control to hook into (golang.org/x/net/icmp), and
// must run before the socket sends. c must be a syscall.Conn (the net
// package's UDP, IP and TCP conns are).
func ProtectConn(c any) error {
	if hook.Load() == nil {
		return nil
	}
	sc, ok := c.(syscall.Conn)
	if !ok {
		return fmt.Errorf("protect socket: %T has no file descriptor", c)
	}
	raw, err := sc.SyscallConn()
	if err != nil {
		return fmt.Errorf("protect socket: %w", err)
	}
	return Control("", "", raw)
}

// Control is a ControlFunc that protects the socket.
func Control(_, _ string, c syscall.RawConn) error {
	if hook.Load() == nil {
		return nil
	}
	var err error
	if cerr := c.Control(func(fd uintptr) { err = Protect(int(fd)) }); cerr != nil {
		return cerr
	}
	return err
}

// Chain returns a ControlFunc that protects the socket and then runs fns
// (nil entries are skipped).
func Chain(fns ...ControlFunc) ControlFunc {
	return func(network, address string, c syscall.RawConn) error {
		if err := Control(network, address, c); err != nil {
			return err
		}
		for _, fn := range fns {
			if fn == nil {
				continue
			}
			if err := fn(network, address, c); err != nil {
				return err
			}
		}
		return nil
	}
}

// Dialer returns a copy of d (nil: a zero Dialer) whose sockets are
// protected before they connect. A Control or ControlContext d already has
// runs after the protection.
func Dialer(d *net.Dialer) *net.Dialer {
	out := &net.Dialer{}
	if d != nil {
		*out = *d
	}
	if cc := out.ControlContext; cc != nil {
		out.ControlContext = func(ctx context.Context, network, address string, c syscall.RawConn) error {
			if err := Control(network, address, c); err != nil {
				return err
			}
			return cc(ctx, network, address, c)
		}
		return out
	}
	out.Control = Chain(out.Control)
	return out
}

// ListenConfig returns a net.ListenConfig whose sockets are protected before
// they bind.
func ListenConfig() *net.ListenConfig {
	return &net.ListenConfig{Control: Control}
}

// Transport returns a new http.Transport with the defaults of
// http.DefaultTransport that dials through a protected Dialer.
func Transport() *http.Transport {
	t := &http.Transport{}
	if d, ok := http.DefaultTransport.(*http.Transport); ok {
		t = d.Clone()
	}
	t.DialContext = Dialer(&net.Dialer{Timeout: 30 * time.Second, KeepAlive: 30 * time.Second}).DialContext
	return t
}

// Resolver returns a resolver for the core's own names: the Go resolver,
// asking the underlying network's DNS servers (SetDNSServers) over
// protected sockets. Without servers it asks fallbackDNS, also protected:
// Android has no resolv.conf, so the system's configuration would be the
// Go resolver's default of 127.0.0.1 and ::1, where nothing answers.
func Resolver() *net.Resolver {
	return &net.Resolver{PreferGo: true, Dial: dialDNS}
}

// fallbackDNS are the public resolvers asked while the host has reported no
// DNS servers for the underlying network (none yet, or an empty list, as
// during a network change or with only Private DNS known). IPv4 and IPv6
// alternate, so an IPv4-only or IPv6-only (NAT64) network finds one.
var fallbackDNS = []netip.AddrPort{
	netip.MustParseAddrPort("1.1.1.1:53"),
	netip.MustParseAddrPort("[2606:4700:4700::1111]:53"),
	netip.MustParseAddrPort("8.8.8.8:53"),
	netip.MustParseAddrPort("[2001:4860:4860::8888]:53"),
}

// dialDNS is the Dial of Resolver: the address the Go resolver picked from
// the system configuration is replaced by the next server of SetDNSServers,
// or of fallbackDNS when there are none.
func dialDNS(ctx context.Context, network, address string) (net.Conn, error) {
	return Dialer(&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, network, nextDNSServer().String())
}

// nextDNSServer rotates through the servers dialDNS asks.
func nextDNSServer() netip.AddrPort {
	list := fallbackDNS
	if l := dnsServers.Load(); l != nil && len(*l) > 0 {
		list = *l
	}
	return list[int(dnsNext.Add(1)-1)%len(list)]
}

// SetDNSServers sets the underlying network's DNS servers (IP addresses,
// port 53 unless given) that Resolver asks. Entries that do not parse are
// skipped; with none left (an empty list included) Resolver asks
// fallbackDNS until servers are set again.
func SetDNSServers(servers []string) error {
	var list []netip.AddrPort
	var bad []string
	for _, s := range servers {
		if ap, err := netip.ParseAddrPort(s); err == nil {
			list = append(list, netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port()))
			continue
		}
		if a, err := netip.ParseAddr(s); err == nil {
			list = append(list, netip.AddrPortFrom(a.Unmap(), 53))
			continue
		}
		bad = append(bad, s)
	}
	if len(list) == 0 {
		dnsServers.Store(nil)
	} else {
		dnsServers.Store(&list)
	}
	if len(bad) > 0 {
		return fmt.Errorf("not DNS server addresses: %v", bad)
	}
	return nil
}

// DNSServers returns the servers set with SetDNSServers.
func DNSServers() []netip.AddrPort {
	if list := dnsServers.Load(); list != nil {
		return append([]netip.AddrPort(nil), *list...)
	}
	return nil
}

// SetNetwork records the host's handle of the network new sockets are bound
// to (Android: Network.getNetworkHandle(), 0: none). The Android hook reads
// it to bind each socket it protects.
func SetNetwork(handle int64) { network.Store(handle) }

// Network returns the handle set with SetNetwork.
func Network() int64 { return network.Load() }

// installDefaults routes the process-wide defaults through protection:
// http.DefaultTransport (and with it http.DefaultClient and every
// http.Client without a Transport) dials through a protected Dialer, and
// net.DefaultResolver (every net.Lookup* and the name lookups of net.Dial
// and zero net.Dialers) is Resolver. It runs once, when the first hook is
// installed, which the host does before wt_start; with the hook removed
// later the transport behaves as before, and names still go to the
// network's servers (or fallbackDNS) through the Go resolver.
func installDefaults() {
	if t, ok := http.DefaultTransport.(*http.Transport); ok {
		t.DialContext = Dialer(&net.Dialer{Timeout: 30 * time.Second, KeepAlive: 30 * time.Second}).DialContext
	}
	net.DefaultResolver.PreferGo = true
	net.DefaultResolver.Dial = dialDNS
}
