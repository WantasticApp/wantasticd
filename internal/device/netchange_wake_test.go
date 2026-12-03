package device

import (
	"context"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/device/wireguard-go/conn"
	wg "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
	"wantastic-agent/internal/platform/sockprotect"
)

// countingBind counts the IPv6 re-pin requests that reach the UDP bind.
type countingBind struct {
	conn.Bind
	nilCalls atomic.Int32 // without announced addresses (network.changed)
	calls    atomic.Int32
}

func (b *countingBind) RefreshIPv6Source(announced []netip.Addr) bool {
	b.calls.Add(1)
	if announced == nil {
		b.nilCalls.Add(1)
	}
	return false
}

func testNetDevice(t *testing.T, cfg *config.Config) (*Device, *wg.Device, *countingBind) {
	t.Helper()
	inner := &countingBind{Bind: conn.NewStdNetBind()}
	bind := newFallbackBind(inner)
	wd := wg.NewDevice(tuntest.NewChannelTUN().TUN(), bind, wg.NewLogger(wg.LogLevelSilent, ""))
	t.Cleanup(wd.Close)
	if err := wd.Up(); err != nil {
		t.Fatal(err)
	}
	wd.StartP2P()
	d := &Device{config: cfg, bind: bind, running: true}
	d.wg.Store(wd)
	d.boundNetwork.Store(sockprotect.Network())
	return d, wd, inner
}

// A path update that moves nothing reopens no socket, so it re-checks the
// IPv6 socket's pinned source instead (macOS: the pinned address may have
// left the interface inside the same /64).
func TestNetworkChangedRefreshesIPv6SourceWithoutAMove(t *testing.T) {
	d, _, bind := testNetDevice(t, &config.Config{DisablePortMapping: true})
	if err := d.NetworkChanged(); err != nil {
		t.Fatal(err)
	}
	if bind.nilCalls.Load() != 1 {
		t.Fatalf("%d source checks on a non-move, want 1", bind.nilCalls.Load())
	}
	if bind.calls.Load() < 2 {
		t.Fatal("the Register did not hand its announced addresses to the bind")
	}
}

// A wake from Doze with the same net_handle and candidates reopens nothing
// but still starts a P2P epoch (NAT mappings expire during Doze); a wake on
// a new handle reopens the sockets and starts exactly one epoch.
func TestWokeFromSleepStartsAnEpochWithoutRebinding(t *testing.T) {
	d, wd, _ := testNetDevice(t, &config.Config{DisablePortMapping: true})
	client := wd.GetP2PClient()
	gen := func() uint64 {
		d.mu.RLock()
		defer d.mu.RUnlock()
		return d.portMapGen
	}
	if err := d.NetworkChanged(); err != nil { // baseline candidates
		t.Fatal(err)
	}
	before := client.Epoch()
	if err := d.WokeFromSleep(); err != nil {
		t.Fatal(err)
	}
	if gen() != 0 {
		t.Fatal("a wake with nothing moved reopened the sockets")
	}
	if client.Epoch() != before+1 {
		t.Fatalf("epoch %d after the wake, want %d", client.Epoch(), before+1)
	}

	old := sockprotect.Network()
	defer sockprotect.SetNetwork(old)
	sockprotect.SetNetwork(old + 9)
	before = client.Epoch()
	if err := d.WokeFromSleep(); err != nil {
		t.Fatal(err)
	}
	if gen() != 1 {
		t.Fatalf("a wake on a new handle: %d rebinds, want 1", gen())
	}
	if client.Epoch() != before+1 {
		t.Fatalf("epoch %d after a wake that rebound, want %d", client.Epoch(), before+1)
	}
	if err := (&Device{}).WokeFromSleep(); err != nil {
		t.Fatal(err)
	}
}

// fakeMapper stands in for the router port mapper: Run holds the mapping
// until cancelled, then spends release on removing it.
type fakeMapper struct {
	release  time.Duration
	started  time.Time
	released time.Time
	done     chan struct{}
}

func (m *fakeMapper) Run(ctx context.Context) {
	<-ctx.Done()
	time.Sleep(m.release)
	m.released = time.Now()
	close(m.done)
}

type fakeMappers struct {
	mu      sync.Mutex
	release []time.Duration
	all     []*fakeMapper
}

func (f *fakeMappers) install(t *testing.T) {
	t.Helper()
	old := newPortMapper
	newPortMapper = func(uint16, func(netip.AddrPort)) interface{ Run(context.Context) } {
		f.mu.Lock()
		defer f.mu.Unlock()
		m := &fakeMapper{started: time.Now(), done: make(chan struct{})}
		if len(f.release) > 0 {
			m.release, f.release = f.release[0], f.release[1:]
		}
		f.all = append(f.all, m)
		return m
	}
	t.Cleanup(func() { newPortMapper = old })
}

func (f *fakeMappers) list() []*fakeMapper {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]*fakeMapper(nil), f.all...)
}

func waitUntil(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// On a move behind the same router the old mapper's release must not land
// after the new mapping: the restart waits for it (bounded), and a release
// that takes longer than the bound (a router that no longer answers) does
// not hold the new mapping back.
func TestRestartPortMappingWaitsForTheOldRelease(t *testing.T) {
	oldWait := portMapReleaseWait
	portMapReleaseWait = 300 * time.Millisecond
	defer func() { portMapReleaseWait = oldWait }()
	mappers := &fakeMappers{release: []time.Duration{100 * time.Millisecond, 2 * time.Second, 200 * time.Millisecond}}
	mappers.install(t)
	d, wd, _ := testNetDevice(t, &config.Config{})

	d.startPortMapping(wd)
	d.restartPortMapping(wd)
	waitUntil(t, "the second mapper", func() bool { return len(mappers.list()) == 2 })
	m := mappers.list()
	<-m[0].done
	if m[1].started.Before(m[0].released) {
		t.Fatalf("new mapping at %v, before the old release ended at %v", m[1].started, m[0].released)
	}

	// The second mapper's release takes 2 s: the third starts after the
	// bound, not after the release.
	restarted := time.Now()
	d.restartPortMapping(wd)
	waitUntil(t, "the third mapper", func() bool { return len(mappers.list()) == 3 })
	m = mappers.list()
	if waited := m[2].started.Sub(restarted); waited < portMapReleaseWait || waited > 1500*time.Millisecond {
		t.Fatalf("third mapper started %v after the restart, want about %v", waited, portMapReleaseWait)
	}
	select {
	case <-m[1].done:
		t.Fatal("the slow release ended before the bound let the new mapper start")
	default:
	}

	// Two restarts in a row while the third mapper releases, then a Stop:
	// no restart's late start survives.
	d.restartPortMapping(wd)
	d.restartPortMapping(wd)
	d.mu.Lock()
	d.running = false
	d.mu.Unlock()
	d.stopPortMapping()
	time.Sleep(2 * portMapReleaseWait)
	if n := len(mappers.list()); n != 3 {
		t.Fatalf("%d mappers after restarts cancelled by a Stop, want 3", n)
	}
	d.mu.RLock()
	defer d.mu.RUnlock()
	if d.portMapCancel != nil {
		t.Fatal("a mapper still runs after Stop")
	}
}

// Two restarts close together start one mapper, not two.
func TestRestartPortMappingTwiceStartsOneMapper(t *testing.T) {
	oldWait := portMapReleaseWait
	portMapReleaseWait = 200 * time.Millisecond
	defer func() { portMapReleaseWait = oldWait }()
	mappers := &fakeMappers{release: []time.Duration{50 * time.Millisecond}}
	mappers.install(t)
	d, wd, _ := testNetDevice(t, &config.Config{})
	d.startPortMapping(wd)
	d.restartPortMapping(wd)
	d.restartPortMapping(wd)
	waitUntil(t, "a new mapper", func() bool { return len(mappers.list()) >= 2 })
	time.Sleep(3 * portMapReleaseWait)
	if n := len(mappers.list()); n != 2 {
		t.Fatalf("%d mappers, want 2 (the first and one restart)", n)
	}
	d.stopPortMapping()
}
