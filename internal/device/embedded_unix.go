//go:build darwin || android

package device

import (
	"errors"
	"fmt"
	"log"
	"net/netip"

	"golang.org/x/sys/unix"

	"wantastic-agent/internal/device/wireguard-go/tun"
)

// EnableEmbedded switches the device package to embedded mode on tunFD, an
// open TUN owned by the host (the packet tunnel provider, the VpnService),
// or -1 when the TUN comes later through SetEmbeddedTUN. A tunFD given here
// stays the host's: each tunnel start works on a duplicate. onChange runs
// whenever NetworkSettings may have changed, sometimes with device locks
// held, so it must only signal (never block or call back into the device).
func EnableEmbedded(tunFD int, onChange func()) error {
	if tunFD < -1 {
		return fmt.Errorf("invalid tun fd %d", tunFD)
	}
	h := newEmbeddedHost(tunFD, onChange)
	// A TUN that comes later, or one Android replaces at each change of
	// routes, needs a tunnel that survives the change.
	h.swap = tunFD < 0 || embeddedTUNSwaps
	if !embedded.CompareAndSwap(nil, h) {
		return errors.New("embedded mode is already on")
	}
	embeddedRoutesInProcess(true)
	return nil
}

// DisableEmbedded leaves embedded mode and closes the TUN fd SetEmbeddedTUN
// handed over. Call it after the device stopped.
func DisableEmbedded() {
	h := embedded.Swap(nil)
	embeddedRoutesInProcess(false)
	if h == nil {
		return
	}
	h.tunMu.Lock()
	defer h.tunMu.Unlock()
	if h.ownFD && h.tunFD >= 0 {
		unix.Close(h.tunFD)
	}
	h.tunFD, h.ownFD = -1, false
}

// SetEmbeddedTUN hands embedded mode a new TUN fd, which the core then owns.
// A running tunnel moves to it without a restart: WireGuard sessions, P2P
// and the hub link are kept, and only packets in flight on the old fd are
// lost. The previous fd given here is closed; one given to EnableEmbedded
// stays the host's. On error fd stays the caller's.
func SetEmbeddedTUN(fd int) error {
	if fd < 0 {
		return fmt.Errorf("invalid tun fd %d", fd)
	}
	h := embedded.Load()
	if h == nil {
		return errors.New("the core is not running")
	}
	return h.setTUN(fd)
}

func (h *embeddedHost) setTUN(fd int) error {
	h.tunMu.Lock()
	defer h.tunMu.Unlock()
	// A stop that got here first (DisableEmbedded clears embedded before it
	// takes tunMu) has already closed the core's fds: taking fd now would
	// leak it, so it stays the caller's.
	if embedded.Load() != h {
		return errors.New("the core is not running")
	}
	if !h.swap {
		return errors.New("the core was started on a fixed tun fd; start it with fd -1 to hand the tun over later")
	}
	if h.active != nil {
		dev, name, err := openEmbeddedTUN(fd, h.active.mtu)
		if err != nil {
			return err
		}
		// A tunnel closing meanwhile takes the next start's fd: this one.
		if h.active.Swap(dev) == nil {
			log.Printf("Embedded TUN moved to fd %d (%s)", fd, tunLabel(name))
		}
	}
	if h.ownFD && h.tunFD >= 0 && h.tunFD != fd {
		unix.Close(h.tunFD)
	}
	h.tunFD, h.ownFD = fd, true
	return nil
}

// startEmbeddedTUN is startTUNMode for embedded mode: the host's TUN instead
// of a new interface, and nothing configured on it (the host applies
// NetworkSettings).
func (d *Device) startEmbeddedTUN(h *embeddedHost) (tun.Device, error) {
	h.reset()
	mtu := d.config.Interface.MTU
	var (
		dev  tun.Device
		name string
		err  error
	)
	h.tunMu.Lock()
	fd := h.tunFD
	if h.swap {
		dev, name, err = h.startSwapTUN(mtu)
	} else {
		dev, name, err = openEmbeddedTUN(fd, mtu)
	}
	h.tunMu.Unlock()
	if err != nil {
		return nil, err
	}
	d.nativeTun = dev
	h.dev.Store(d)
	d.exitGuard.setTenant(d.config.Interface.Addresses, d.config.Server.AllowedIPs)
	d.mu.Lock()
	d.tunName = name
	d.mu.Unlock()
	if fd < 0 {
		log.Printf("Embedded TUN up, waiting for the host's tun fd, mtu %d", mtu)
	} else {
		log.Printf("Embedded TUN up on fd %d (%s), mtu %d", fd, tunLabel(name), mtu)
	}
	return &embeddedTUN{exitGuardTUN: exitGuardTUN{Device: dev, guard: d.exitGuard}, pings: &h.pings}, nil
}

// startSwapTUN opens the swappable TUN of a tunnel start, on the current fd
// when there is one. The caller holds h.tunMu.
func (h *embeddedHost) startSwapTUN(mtu int) (tun.Device, string, error) {
	if mtu <= 0 {
		mtu = 1420
	}
	var st *swapTUN
	st = newSwapTUN(mtu, func() {
		h.tunMu.Lock()
		if h.active == st {
			h.active = nil
		}
		h.tunMu.Unlock()
	})
	name := ""
	if h.tunFD >= 0 {
		dev, n, err := openEmbeddedTUN(h.tunFD, mtu)
		if err != nil {
			return nil, "", err
		}
		_ = st.Swap(dev)
		name = n
	}
	h.active = st
	return st, name, nil
}

func tunLabel(name string) string {
	if name == "" {
		return "no interface name"
	}
	return name
}

// embeddedTUN is the exit guard's TUN plus the core's own pings: echo
// replies to DialTunnelPing connections are taken off the write path and
// never reach the host's fd.
type embeddedTUN struct {
	exitGuardTUN
	pings *tunnelPings
}

func (t *embeddedTUN) Write(bufs [][]byte, offset int) (int, error) {
	// No ping waits for a reply (nearly always): nothing to take.
	if t.pings.n.Load() == 0 {
		return t.exitGuardTUN.Write(bufs, offset)
	}
	keep := bufs[:0:0]
	taken := false
	for i, b := range bufs {
		if len(b) > offset && t.pings.take(b[offset:]) {
			if !taken {
				taken = true
				keep = append(make([][]byte, 0, len(bufs)), bufs[:i]...)
			}
			continue
		}
		if taken {
			keep = append(keep, b)
		}
	}
	if !taken {
		return t.exitGuardTUN.Write(bufs, offset)
	}
	if len(keep) > 0 {
		if _, err := t.exitGuardTUN.Write(keep, offset); err != nil {
			return 0, err
		}
	}
	return len(bufs), nil
}

// dupTUNFD duplicates the host's fd for one tunnel device, close-on-exec
// and non-blocking, so the runtime poller owns it and Close ends a pending
// Read.
func dupTUNFD(fd int) (int, error) {
	nfd, err := unix.Dup(fd)
	if err != nil {
		return -1, fmt.Errorf("dup tun fd %d: %w", fd, err)
	}
	unix.CloseOnExec(nfd)
	if err := unix.SetNonblock(nfd, true); err != nil {
		unix.Close(nfd)
		return -1, fmt.Errorf("tun fd %d: set non-blocking: %w", fd, err)
	}
	return nfd, nil
}

// recordRouteOS records a route change in embedded mode and reports whether
// it did (false: not embedded, run the OS command).
func recordRouteOS(prefix netip.Prefix, add bool) bool {
	h := embedded.Load()
	if h == nil {
		return false
	}
	if add {
		h.addRoute(prefix)
	} else {
		h.removeRoute(prefix)
	}
	return true
}
