package device

import (
	"os"
	"sync"
	"sync/atomic"

	"wantastic-agent/internal/device/wireguard-go/tun"
)

// swapTUN is a tun.Device whose fd the host can replace while WireGuard
// runs on it (embedded mode with SetEmbeddedTUN). Each fd is one generation;
// Swap moves reads and writes to the new one and closes the old one, which
// ends a Read blocked on it, and that Read carries on on the new one. So
// WireGuard keypairs, P2P sessions and the hub link survive the change; only
// packets in flight on the old fd are lost. Before the first generation
// (the host started the core with fd -1) Read waits and Write drops.
type swapTUN struct {
	mtu     int
	events  chan tun.Event
	onClose func()
	// dropped counts packets written with no generation to take them.
	dropped atomic.Uint64

	mu     sync.Mutex
	cur    tun.Device
	gen    uint64
	closed bool
	// ready is closed and replaced at each Swap and at Close: it wakes the
	// readers waiting for a generation.
	ready chan struct{}
}

// newSwapTUN returns a swapTUN with no generation yet. Its MTU is the
// tunnel's, which the host applies to every fd it hands over. onClose runs
// once after Close.
func newSwapTUN(mtu int, onClose func()) *swapTUN {
	t := &swapTUN{mtu: mtu, events: make(chan tun.Event, 1), onClose: onClose, ready: make(chan struct{})}
	t.events <- tun.EventUp
	return t
}

// Swap makes dev the current generation and closes the previous one. After
// Close it closes dev and returns os.ErrClosed.
func (t *swapTUN) Swap(dev tun.Device) error {
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		dev.Close()
		return os.ErrClosed
	}
	old := t.cur
	t.cur = dev
	t.gen++
	close(t.ready)
	t.ready = make(chan struct{})
	t.mu.Unlock()
	if old != nil {
		old.Close()
	}
	return nil
}

func (t *swapTUN) current() (dev tun.Device, gen uint64, ready <-chan struct{}, closed bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.cur, t.gen, t.ready, t.closed
}

// swapped reports whether the generation changed since gen, the TUN still
// open.
func (t *swapTUN) swapped(gen uint64) bool {
	_, now, _, closed := t.current()
	return !closed && now != gen
}

// Dropped returns the number of packets written while no generation could
// take them.
func (t *swapTUN) Dropped() uint64 { return t.dropped.Load() }

func (t *swapTUN) Read(bufs [][]byte, sizes []int, offset int) (int, error) {
	for {
		dev, gen, ready, closed := t.current()
		if closed {
			return 0, os.ErrClosed
		}
		if dev == nil {
			<-ready
			continue
		}
		n, err := dev.Read(bufs, sizes, offset)
		if err != nil && n == 0 && t.swapped(gen) {
			continue // the old fd was closed under the read
		}
		return n, err
	}
}

func (t *swapTUN) Write(bufs [][]byte, offset int) (int, error) {
	dev, gen, _, closed := t.current()
	if closed {
		return 0, os.ErrClosed
	}
	if dev == nil {
		t.dropped.Add(uint64(len(bufs)))
		return len(bufs), nil
	}
	n, err := dev.Write(bufs, offset)
	if err != nil && t.swapped(gen) {
		t.dropped.Add(uint64(len(bufs) - n))
		return len(bufs), nil
	}
	return n, err
}

func (t *swapTUN) File() *os.File {
	if dev, _, _, _ := t.current(); dev != nil {
		return dev.File()
	}
	return nil
}

func (t *swapTUN) MTU() (int, error) { return t.mtu, nil }

func (t *swapTUN) Name() (string, error) {
	if dev, _, _, _ := t.current(); dev != nil {
		return dev.Name()
	}
	return "", nil
}

func (t *swapTUN) Events() <-chan tun.Event { return t.events }

// BatchSize is 1: the hosts' fds carry one packet per read and write (no
// virtio header), and the batch size must not change across generations.
func (t *swapTUN) BatchSize() int { return 1 }

func (t *swapTUN) Close() error {
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return nil
	}
	t.closed = true
	old := t.cur
	t.cur = nil
	close(t.ready)
	close(t.events)
	t.mu.Unlock()
	var err error
	if old != nil {
		err = old.Close()
	}
	if t.onClose != nil {
		t.onClose()
	}
	return err
}
