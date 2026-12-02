//go:build darwin

package device

import (
	"io"
	"log"
	"os"
	"strings"
	"sync"

	"golang.org/x/sys/unix"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/device/wireguard-go/tun"
)

// embeddedTUNSwaps is false: the macOS and iOS hosts keep one utun for the
// whole session and apply changed settings to it live.
const embeddedTUNSwaps = false

// embeddedRoutesInProcess has P2P candidate collection read the IPv6
// default route without netstat while embedded.
func embeddedRoutesInProcess(on bool) { conn.SetInProcessRoutes(on) }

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
	nfd, err := dupTUNFD(fd)
	if err != nil {
		return nil, err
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
