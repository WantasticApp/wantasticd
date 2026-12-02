//go:build darwin

package device

import (
	"errors"
	"fmt"
	"io"
	"log"
	"net/netip"
	"os"
	"strings"
	"sync"

	"golang.org/x/sys/unix"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/device/wireguard-go/tun"
)

// EnableEmbedded switches the device package to embedded mode on tunFD, an
// open utun owned by the host (the packet tunnel provider). The fd stays the
// host's: each tunnel start works on a duplicate. onChange runs whenever
// NetworkSettings may have changed, sometimes with device locks held, so it
// must only signal (never block or call back into the device).
func EnableEmbedded(tunFD int, onChange func()) error {
	if tunFD < 0 {
		return fmt.Errorf("invalid tun fd %d", tunFD)
	}
	if !embedded.CompareAndSwap(nil, newEmbeddedHost(tunFD, onChange)) {
		return errors.New("embedded mode is already on")
	}
	// P2P candidate collection reads the IPv6 default route without netstat.
	conn.SetInProcessRoutes(true)
	return nil
}

// DisableEmbedded leaves embedded mode. Call it after the device stopped.
func DisableEmbedded() {
	embedded.Store(nil)
	conn.SetInProcessRoutes(false)
}

// startEmbeddedTUN is startTUNMode for embedded mode: the host's utun instead
// of a new interface, and nothing configured on it (the host applies
// NetworkSettings).
func (d *Device) startEmbeddedTUN(h *embeddedHost) (tun.Device, error) {
	h.reset()
	dev, name, err := openEmbeddedTUN(h.tunFD, d.config.Interface.MTU)
	if err != nil {
		return nil, err
	}
	d.nativeTun = dev
	d.exitGuard.setTenant(d.config.Interface.Addresses, d.config.Server.AllowedIPs)
	d.mu.Lock()
	d.tunName = name
	d.mu.Unlock()
	if name == "" {
		name = "no interface name"
	}
	log.Printf("Embedded TUN up on fd %d (%s), mtu %d", h.tunFD, name, d.config.Interface.MTU)
	return &embeddedTUN{exitGuardTUN: exitGuardTUN{Device: dev, guard: d.exitGuard}, pings: &h.pings}, nil
}

// embeddedTUN is the exit guard's TUN plus the core's own pings: echo
// replies to DialTunnelPing connections are taken off the write path and
// never reach the host's fd.
type embeddedTUN struct {
	exitGuardTUN
	pings *tunnelPings
}

func (t *embeddedTUN) Write(bufs [][]byte, offset int) (int, error) {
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

// openEmbeddedTUN opens a tun.Device on a duplicate of fd, so closing the
// device (disconnect, account switch) leaves the host's fd open for the next
// start. tun.CreateTUNFromFile is tried first, with MTU 0 as wireguard-apple
// does: the host's network settings set the MTU, and the extension may not
// make the ioctl. When the fd is not a utun it can take (the socketpair the
// tests use, or no route socket in the sandbox) a plain fdTUN with the same
// framing carries the packets.
func openEmbeddedTUN(fd, mtu int) (tun.Device, string, error) {
	f, err := dupTUNFile(fd)
	if err != nil {
		return nil, "", err
	}
	dev, err := tun.CreateTUNFromFile(f, 0) // closes f on error
	if err == nil {
		name, _ := dev.Name()
		return dev, name, nil
	}
	log.Printf("Embedded TUN: fd %d is not a utun this process can monitor (%v); using it as a plain packet fd", fd, err)
	if f, err = dupTUNFile(fd); err != nil {
		return nil, "", err
	}
	// Asked on the host's fd: File.Fd would put the duplicate back into
	// blocking mode.
	name, err := unix.GetsockoptString(fd, 2 /* SYSPROTO_CONTROL */, 2 /* UTUN_OPT_IFNAME */)
	if err != nil || !strings.HasPrefix(name, "utun") {
		name = "" // other sockets answer the option number with something else
	}
	if mtu <= 0 {
		mtu = 1420
	}
	return newFDTUN(f, name, mtu), name, nil
}

func dupTUNFile(fd int) (*os.File, error) {
	nfd, err := unix.Dup(fd)
	if err != nil {
		return nil, fmt.Errorf("dup tun fd %d: %w", fd, err)
	}
	unix.CloseOnExec(nfd)
	// Non-blocking, so the runtime poller owns it and Close ends a pending Read.
	if err := unix.SetNonblock(nfd, true); err != nil {
		unix.Close(nfd)
		return nil, fmt.Errorf("tun fd %d: set non-blocking: %w", fd, err)
	}
	return os.NewFile(uintptr(nfd), "utun"), nil
}

// fdTUN is a tun.Device on any packet fd with the utun framing: a 4-byte
// address family before each packet.
type fdTUN struct {
	file      *os.File
	name      string
	mtu       int
	events    chan tun.Event
	closeOnce sync.Once
}

func newFDTUN(f *os.File, name string, mtu int) *fdTUN {
	t := &fdTUN{file: f, name: name, mtu: mtu, events: make(chan tun.Event, 1)}
	t.events <- tun.EventUp
	return t
}

func (t *fdTUN) File() *os.File           { return t.file }
func (t *fdTUN) MTU() (int, error)        { return t.mtu, nil }
func (t *fdTUN) Name() (string, error)    { return t.name, nil }
func (t *fdTUN) Events() <-chan tun.Event { return t.events }
func (t *fdTUN) BatchSize() int           { return 1 }
func (t *fdTUN) addrFamily(pkt []byte) (byte, error) {
	if len(pkt) == 0 {
		return 0, unix.EAFNOSUPPORT
	}
	switch pkt[0] >> 4 {
	case 4:
		return unix.AF_INET, nil
	case 6:
		return unix.AF_INET6, nil
	}
	return 0, unix.EAFNOSUPPORT
}

func (t *fdTUN) Read(bufs [][]byte, sizes []int, offset int) (int, error) {
	if offset < 4 {
		return 0, io.ErrShortBuffer
	}
	n, err := t.file.Read(bufs[0][offset-4:])
	if n < 4 {
		return 0, err
	}
	sizes[0] = n - 4
	return 1, err
}

func (t *fdTUN) Write(bufs [][]byte, offset int) (int, error) {
	if offset < 4 {
		return 0, io.ErrShortBuffer
	}
	for i, buf := range bufs {
		af, err := t.addrFamily(buf[offset:])
		if err != nil {
			return i, err
		}
		buf = buf[offset-4:]
		buf[0], buf[1], buf[2], buf[3] = 0, 0, 0, af
		if _, err := t.file.Write(buf); err != nil {
			return i, err
		}
	}
	return len(bufs), nil
}

func (t *fdTUN) Close() error {
	var err error
	t.closeOnce.Do(func() {
		err = t.file.Close()
		close(t.events)
	})
	return err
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
