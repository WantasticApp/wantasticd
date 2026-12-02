package device

import (
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"runtime"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
)

// The legacy 56-byte type-6 "punch" carried no MAC: anyone who saw (or
// guessed) a receiver index could move a roaming peer's endpoint to an
// address of their choice. It must change nothing now.
//
// In this tree the branch was already unreachable for endpoint changes (the
// handshake worker dropped type 6 in its first switch), but each forged
// packet still crossed into the handshake queue and logged an error. Now it
// is dropped at the socket like any other malformed datagram.
func TestLegacyUnauthenticatedPunchChangesNoEndpoint(t *testing.T) {
	var forging atomic.Bool
	var errorsLogged atomic.Int32
	pair := genLoggedTestPair(t, func(format string, args ...any) {
		// Any error dev0 logs while only forged packets arrive came from
		// them (the old code: "Invalid packet ended up in the handshake
		// queue").
		if forging.Load() {
			errorsLogged.Add(1)
		}
	})
	pair.Send(t, Ping, nil) // completes a handshake, so dev0 holds a live receiver index

	var peer *Peer
	pair[0].dev.peers.RLock()
	for _, p := range pair[0].dev.peers.keyMap {
		peer = p
	}
	pair[0].dev.peers.RUnlock()
	keypair := peer.keypairs.Current()
	if keypair == nil {
		t.Fatal("no session after the handshake")
	}
	peer.EnableRoaming() // direct P2P peers roam; that is what made this exploitable
	peer.endpoint.Lock()
	before := peer.endpoint.val.DstToString()
	peer.endpoint.Unlock()

	attacker, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer attacker.Close()
	forged := make([]byte, 56)
	binary.LittleEndian.PutUint32(forged[0:4], 6)
	binary.LittleEndian.PutUint32(forged[4:8], keypair.localIndex)
	binary.LittleEndian.PutUint32(forged[8:12], 0x41414141)
	target := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(pair[0].dev.net.port)}
	forging.Store(true)
	for range 3 {
		if _, err := attacker.WriteToUDP(forged, target); err != nil {
			t.Fatal(err)
		}
	}
	time.Sleep(200 * time.Millisecond)
	forging.Store(false)

	peer.endpoint.Lock()
	after := peer.endpoint.val.DstToString()
	peer.endpoint.Unlock()
	if after != before {
		t.Fatalf("unauthenticated 56-byte punch moved the endpoint %s -> %s (attacker %s)", before, after, attacker.LocalAddr())
	}
	if n := errorsLogged.Load(); n != 0 {
		t.Fatalf("forged 56-byte packets made dev0 log %d errors (they reached the handshake queue)", n)
	}
	if n := len(pair[0].dev.queue.handshake.c); n != 0 {
		t.Fatalf("%d packets left in the handshake queue", n)
	}
	// The tunnel still works in the direction that uses the endpoint.
	pair.Send(t, Pong, nil)
}

// genLoggedTestPair is genTestPair on real sockets with dev0's errors passed
// to errorf.
func genLoggedTestPair(t *testing.T, errorf func(format string, args ...any)) (pair testPair) {
	t.Helper()
	cfg, endpointCfg := genConfigs(t)
	for i := range pair {
		p := &pair[i]
		p.tun = tuntest.NewChannelTUN()
		p.ip = netip.AddrFrom4([4]byte{1, 0, 0, byte(i + 1)})
		logger := NewLogger(LogLevelError, fmt.Sprintf("dev%d: ", i))
		if i == 0 {
			logger.Errorf = errorf
		}
		p.dev = NewDevice(p.tun.TUN(), conn.NewDefaultBind(), logger)
		if err := p.dev.IpcSet(cfg[i]); err != nil {
			t.Fatal(err)
		}
		if err := p.dev.Up(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(p.dev.Close)
		endpointCfg[i^1] = fmt.Sprintf(endpointCfg[i^1], p.dev.net.port)
	}
	for i := range pair {
		if err := pair[i].dev.IpcSet(endpointCfg[i]); err != nil {
			t.Fatal(err)
		}
	}
	return pair
}

// ICMP errors surface on the WireGuard socket as ECONNREFUSED and friends.
// They are not fatal to the socket and must neither stop nor slow the loop.
func TestReceiveLoopSurvivesICMPErrors(t *testing.T) {
	var refused error = syscall.ECONNREFUSED
	if runtime.GOOS == "windows" {
		refused = syscall.Errno(10054) // WSAECONNRESET
	}
	for _, err := range []error{
		refused,
		&net.OpError{Op: "read", Net: "udp", Err: os.NewSyscallError("recvmsg", refused)},
		fmt.Errorf("batch: %w", &net.OpError{Op: "read", Net: "udp", Err: refused}),
	} {
		if !isIgnorableReceiveError(err) {
			t.Fatalf("%v is not ignorable", err)
		}
	}
	for _, err := range []error{net.ErrClosed, errors.New("boom"), syscall.EBADF} {
		if isIgnorableReceiveError(err) {
			t.Fatalf("%v treated as ignorable", err)
		}
	}

	pair := genTestPair(t, false)
	dev := pair[0].dev
	const icmpErrors = 256
	var calls atomic.Int32
	recv := conn.ReceiveFunc(func(packets [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
		if calls.Add(1) <= icmpErrors {
			return 0, &net.OpError{Op: "read", Net: "udp", Err: os.NewSyscallError("recvmsg", refused)}
		}
		return 0, net.ErrClosed
	})
	dev.queue.decryption.wg.Add(1)
	dev.queue.handshake.wg.Add(1)
	dev.net.stopping.Add(1)
	done := make(chan struct{})
	start := time.Now()
	go func() {
		dev.RoutineReceiveIncoming(1, recv)
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("receive loop stalled on ICMP errors")
	}
	if got := calls.Load(); got != icmpErrors+1 {
		t.Fatalf("receive loop stopped after %d reads, want %d (it gave up on an ICMP error)", got, icmpErrors+1)
	}
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("receive loop slept on ICMP errors: %s", elapsed)
	}
}
