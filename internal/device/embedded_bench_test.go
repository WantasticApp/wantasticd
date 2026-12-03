//go:build darwin || android

package device

import (
	"encoding/binary"
	"net/netip"
	"testing"

	"wantastic-agent/internal/device/wireguard-go/tun"
)

// Benchmarks of the extension's packet path: WireGuard writes decrypted
// packets through embeddedTUN -> exitGuardTUN -> (swapTUN) -> the fd, and
// reads outbound packets through swapTUN. The sink TUN does no work, so
// these measure only the wrappers: allocations and copies per packet.

// sinkTUN accepts every write and answers every read with one packet.
type sinkTUN struct {
	tun.Device
	pkt []byte
}

func (s *sinkTUN) Write(bufs [][]byte, offset int) (int, error) { return len(bufs), nil }

func (s *sinkTUN) Read(bufs [][]byte, sizes []int, offset int) (int, error) {
	sizes[0] = copy(bufs[0][offset:], s.pkt)
	return 1, nil
}

func (s *sinkTUN) Close() error { return nil }

// benchPacket is a 1,280-byte UDP packet between two tenant addresses at
// WireGuard's write offset.
func benchPacket(src, dst string) []byte {
	const offset = 16
	b := make([]byte, offset+1280)
	p := b[offset:]
	p[0], p[8], p[9] = 0x45, 64, 17
	binary.BigEndian.PutUint16(p[2:4], 1280)
	s, d := netip.MustParseAddr(src).As4(), netip.MustParseAddr(dst).As4()
	copy(p[12:16], s[:])
	copy(p[16:20], d[:])
	return b
}

func benchEmbeddedTUN(pings bool) (*embeddedTUN, func()) {
	guard := newExitGuard()
	guard.setTenant([]netip.Prefix{netip.MustParsePrefix("10.6.85.98/32")}, []string{"10.6.0.0/16"})
	p := &tunnelPings{}
	t := &embeddedTUN{exitGuardTUN: exitGuardTUN{Device: &sinkTUN{}, guard: guard}, pings: p}
	if !pings {
		return t, func() {}
	}
	c := &tunnelPingConn{pings: p, remote: netip.MustParseAddr("10.6.85.1"), replies: make(chan []byte, 1), closed: make(chan struct{})}
	if err := p.register(c); err != nil {
		panic(err)
	}
	return t, func() { _ = c.Close() }
}

// BenchmarkEmbeddedTUNWrite: one decrypted tenant packet per Write (the
// darwin utun batch), no ping connection open: the common case.
func BenchmarkEmbeddedTUNWrite(b *testing.B) {
	t, done := benchEmbeddedTUN(false)
	defer done()
	bufs := [][]byte{benchPacket("10.6.85.1", "10.6.85.98")}
	b.SetBytes(1280)
	b.ReportAllocs()
	for b.Loop() {
		if _, err := t.Write(bufs, 16); err != nil {
			b.Fatal(err)
		}
	}
}

// BenchmarkEmbeddedTUNWritePingOpen: the same while a ping connection waits
// for replies (the tray pings every 3 s while its menu is open).
func BenchmarkEmbeddedTUNWritePingOpen(b *testing.B) {
	t, done := benchEmbeddedTUN(true)
	defer done()
	bufs := [][]byte{benchPacket("10.6.85.1", "10.6.85.98")}
	b.SetBytes(1280)
	b.ReportAllocs()
	for b.Loop() {
		if _, err := t.Write(bufs, 16); err != nil {
			b.Fatal(err)
		}
	}
}

// BenchmarkEmbeddedTUNWriteBatch: a 32-packet batch (Android's fd and a
// future batched utun).
func BenchmarkEmbeddedTUNWriteBatch(b *testing.B) {
	t, done := benchEmbeddedTUN(false)
	defer done()
	bufs := make([][]byte, 32)
	for i := range bufs {
		bufs[i] = benchPacket("10.6.85.1", "10.6.85.98")
	}
	b.SetBytes(32 * 1280)
	b.ReportAllocs()
	for b.Loop() {
		if _, err := t.Write(bufs, 16); err != nil {
			b.Fatal(err)
		}
	}
}

// BenchmarkSwapTUNWrite and BenchmarkSwapTUNRead: the swappable TUN in
// front of the fd (Android, and any host that starts the core on fd -1).
func BenchmarkSwapTUNWrite(b *testing.B) {
	st := newSwapTUN(1280, nil)
	_ = st.Swap(&sinkTUN{})
	defer st.Close()
	bufs := [][]byte{benchPacket("10.6.85.1", "10.6.85.98")}
	b.SetBytes(1280)
	b.ReportAllocs()
	for b.Loop() {
		if _, err := st.Write(bufs, 16); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkSwapTUNRead(b *testing.B) {
	st := newSwapTUN(1280, nil)
	_ = st.Swap(&sinkTUN{pkt: benchPacket("10.6.85.98", "10.6.85.1")[16:]})
	defer st.Close()
	bufs := [][]byte{make([]byte, 16+1500)}
	sizes := []int{0}
	b.SetBytes(1280)
	b.ReportAllocs()
	for b.Loop() {
		if _, err := st.Read(bufs, sizes, 16); err != nil {
			b.Fatal(err)
		}
	}
}

// BenchmarkSwapTUNWriteParallel: the decrypt routines and the TUN reader
// hit the swapTUN from several goroutines at once.
func BenchmarkSwapTUNWriteParallel(b *testing.B) {
	st := newSwapTUN(1280, nil)
	_ = st.Swap(&sinkTUN{})
	defer st.Close()
	b.SetBytes(1280)
	b.ReportAllocs()
	b.RunParallel(func(pb *testing.PB) {
		bufs := [][]byte{benchPacket("10.6.85.1", "10.6.85.98")}
		for pb.Next() {
			if _, err := st.Write(bufs, 16); err != nil {
				b.Error(err)
				return
			}
		}
	})
}
