//go:build darwin

package embedcore

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"runtime/pprof"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"wantastic-agent/internal/device"
	"wantastic-agent/internal/device/wireguard-go/conn"
	wgdevice "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
)

// The memory soak of the embedded engine (apple/ios/README.md, "Memory
// budget"). It runs only when asked:
//
//	WANTASTIC_SOAK_PEERS=50,500 go test -run TestMemorySoak -v ./internal/embedcore
//	WANTASTIC_SOAK_PEERS=50,500 go test -tags wantastic_iosbudget -run TestMemorySoak -v ./internal/embedcore
//
// The second line builds the iOS budget into this darwin test binary: the
// iOS WireGuard queue and pool sizes (queueconstants_ios.go) and the iOS
// defaults of Budget, which Start applies. Optional: WANTASTIC_SOAK_SECONDS
// (traffic time, default 30), WANTASTIC_SOAK_WINDOW (packets in flight,
// default 256), WANTASTIC_SOAK_BUDGET (a "budget" request the child sends
// before it starts the core, such as {"memory_limit_mb":40}) and
// WANTASTIC_SOAK_HEAP_PROFILE (heap profiles at the end of the idle and the
// traffic phase).
//
// Each peer count runs the engine in a child process of its own (this test
// binary again), so its peak RSS and phys_footprint are the engine's alone:
// the stand-in hub and the N WireGuard peers live in this process. The
// child starts the core on a socketpair standing in for the utun, adds the
// N peers to its WireGuard device as direct (P2P) peers, waits for WUSP to
// warm up, then sends UDP packets through the fd to every peer in turn; each
// peer reflects them, so the traffic is sustained in both directions with a
// fixed number of packets in flight. This process samples the child's
// phys_footprint (what jetsam counts on iOS) with footprint(1).

// soakSpec is what the child is told.
type soakSpec struct {
	ClientPriv string     `json:"client_priv"`
	HubPub     string     `json:"hub_pub"`
	HubPort    int        `json:"hub_port"`
	Peers      []soakPeer `json:"peers"`
	Seconds    int        `json:"seconds"`
	Window     int        `json:"window"`
}

type soakPeer struct {
	Pub  string `json:"pub"`
	Port int    `json:"port"`
	IP   string `json:"ip"`
}

// soakResult is what the child reports.
type soakResult struct {
	Peers            int     `json:"peers"`
	Seconds          float64 `json:"seconds"`
	Sent             uint64  `json:"sent"`
	Received         uint64  `json:"received"`
	MbitPerSecond    float64 `json:"mbit_per_second"`
	PeakHeapInuseMB  float64 `json:"peak_heap_inuse_mb"`
	PeakGoSysMB      float64 `json:"peak_go_sys_mb"`
	PeakStackMB      float64 `json:"peak_stack_mb"`
	PeakGoroutines   int     `json:"peak_goroutines"`
	IdleHeapInuseMB  float64 `json:"idle_heap_inuse_mb"`
	IdleGoroutines   int     `json:"idle_goroutines"`
	NumGC            uint32  `json:"num_gc"`
	GCCPUFraction    float64 `json:"gc_cpu_fraction"`
	MemoryLimitMB    float64 `json:"memory_limit_mb"`
	GCPercent        int     `json:"gc_percent"`
	QueueOutbound    int     `json:"queue_outbound"`
	PreallocBuffers  int     `json:"prealloc_buffers"`
	MaxSegmentSize   int     `json:"max_segment_size"`
	SelfMaxRSSMB     float64 `json:"self_max_rss_mb"`
	WireGuardPeers   int     `json:"wireguard_peers"`
	IdleFootprintMB  float64 `json:"idle_footprint_mb"`
	PeakFootprintMB  float64 `json:"peak_footprint_mb"`
	ChildMaxRSSMB    float64 `json:"child_max_rss_mb"`
	ChildGoMaxProcs  int     `json:"gomaxprocs"`
	BudgetDescriptor string  `json:"budget"`
}

const soakMarker = "SOAK_RESULT "

func TestMemorySoak(t *testing.T) {
	list := strings.TrimSpace(os.Getenv("WANTASTIC_SOAK_PEERS"))
	if list == "" || os.Getenv("WANTASTIC_SOAK_SPEC") != "" {
		t.Skip("set WANTASTIC_SOAK_PEERS (for example 50,500) to run the memory soak")
	}
	seconds := envInt("WANTASTIC_SOAK_SECONDS", 30)
	window := envInt("WANTASTIC_SOAK_WINDOW", 256)
	var results []soakResult
	for _, f := range strings.Split(list, ",") {
		n, err := strconv.Atoi(strings.TrimSpace(f))
		if err != nil || n < 0 {
			t.Fatalf("WANTASTIC_SOAK_PEERS: %q", f)
		}
		results = append(results, runSoak(t, n, seconds, window))
	}
	for _, r := range results {
		b, _ := json.Marshal(r)
		t.Logf("%s%s", soakMarker, b)
	}
	t.Logf("%-6s %-10s %-10s %-10s %-10s %-10s %-8s %-6s %-8s %-8s", "peers", "footprint", "idle_fp", "maxrss", "heap_pk", "gosys_pk", "gorout", "gc", "gc_cpu", "Mbit/s")
	for _, r := range results {
		t.Logf("%-6d %-10.1f %-10.1f %-10.1f %-10.1f %-10.1f %-8d %-6d %-8.3f %-8.1f", r.Peers, r.PeakFootprintMB, r.IdleFootprintMB, r.ChildMaxRSSMB,
			r.PeakHeapInuseMB, r.PeakGoSysMB, r.PeakGoroutines, r.NumGC, r.GCCPUFraction, r.MbitPerSecond)
	}
}

func envInt(name string, def int) int {
	if v, err := strconv.Atoi(strings.TrimSpace(os.Getenv(name))); err == nil && v > 0 {
		return v
	}
	return def
}

// runSoak runs one child engine against n reflecting peers.
func runSoak(t *testing.T, n, seconds, window int) soakResult {
	t.Helper()
	clientPriv, clientPub := newKey(t)
	hubPub, hubPort, _ := startHub(t, clientPub)
	spec := soakSpec{
		ClientPriv: base64.StdEncoding.EncodeToString(clientPriv[:]),
		HubPub:     base64.StdEncoding.EncodeToString(hubPub[:]),
		HubPort:    hubPort,
		Seconds:    seconds,
		Window:     window,
	}
	for i := range n {
		ip := netip.AddrFrom4([4]byte{10, 99, byte(1 + i/250), byte(1 + i%250)})
		pub, port := startReflector(t, clientPub, ip)
		spec.Peers = append(spec.Peers, soakPeer{Pub: hex.EncodeToString(pub[:]), Port: port, IP: ip.String()})
	}
	specPath := filepath.Join(t.TempDir(), "spec.json")
	b, _ := json.Marshal(spec)
	if err := os.WriteFile(specPath, b, 0o600); err != nil {
		t.Fatal(err)
	}

	cmd := exec.Command(os.Args[0], "-test.run=^TestMemorySoakChild$", "-test.v", "-test.timeout=10m")
	cmd.Env = append(os.Environ(), "WANTASTIC_SOAK_SPEC="+specPath)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	pid := cmd.Process.Pid

	// Sample the child's footprint while it runs: "IDLE" and "TRAFFIC" lines
	// mark the phases.
	var (
		mu         sync.Mutex
		phase      string
		idleFP     float64
		peakFP     float64
		resultLine string
	)
	stop := make(chan struct{})
	var sampler sync.WaitGroup
	sampler.Add(1)
	go func() {
		defer sampler.Done()
		for {
			select {
			case <-stop:
				return
			case <-time.After(time.Second):
			}
			mb := footprintMB(pid)
			mu.Lock()
			switch phase {
			case "IDLE":
				idleFP = max(idleFP, mb)
			case "TRAFFIC":
				peakFP = max(peakFP, mb)
			}
			mu.Unlock()
		}
	}()
	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for sc.Scan() {
		line := sc.Text()
		switch {
		case strings.HasPrefix(line, "SOAK_PHASE "):
			mu.Lock()
			phase = strings.TrimPrefix(line, "SOAK_PHASE ")
			mu.Unlock()
			if phase == "IDLE" {
				// One sample at once, so a short idle phase still has one.
				if mb := footprintMB(pid); mb > 0 {
					mu.Lock()
					idleFP = max(idleFP, mb)
					mu.Unlock()
				}
			}
		case strings.Contains(line, soakMarker):
			resultLine = line[strings.Index(line, soakMarker)+len(soakMarker):]
		case strings.Contains(line, "--- FAIL") || strings.Contains(line, "panic:"):
			t.Log(line)
		}
	}
	err = cmd.Wait()
	close(stop)
	sampler.Wait()
	if err != nil {
		t.Fatalf("soak child with %d peers: %v", n, err)
	}
	var r soakResult
	if err := json.Unmarshal([]byte(resultLine), &r); err != nil {
		t.Fatalf("soak child with %d peers reported %q: %v", n, resultLine, err)
	}
	if ru, ok := cmd.ProcessState.SysUsage().(*syscall.Rusage); ok {
		r.ChildMaxRSSMB = float64(ru.Maxrss) / (1 << 20) // bytes on darwin
	}
	r.IdleFootprintMB, r.PeakFootprintMB = idleFP, peakFP
	return r
}

var footprintRE = regexp.MustCompile(`Footprint: ([0-9]+) B`)

// footprintMB is the process's phys_footprint, the figure jetsam holds an
// iOS extension to, or 0 when footprint(1) cannot tell.
func footprintMB(pid int) float64 {
	out, err := exec.Command("/usr/bin/footprint", "-f", "bytes", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		return 0
	}
	m := footprintRE.FindSubmatch(out)
	if m == nil {
		return 0
	}
	v, _ := strconv.ParseFloat(string(m[1]), 64)
	return v / (1 << 20)
}

// startReflector runs a WireGuard peer at ip that sends every packet it
// receives back with source and destination swapped.
func startReflector(t *testing.T, clientPub [32]byte, ip netip.Addr) (pub [32]byte, port int) {
	t.Helper()
	priv, pub := newKey(t)
	ch := tuntest.NewChannelTUN()
	dev := wgdevice.NewDevice(ch.TUN(), conn.NewDefaultBind(), wgdevice.NewLogger(wgdevice.LogLevelSilent, ""))
	cfg := fmt.Sprintf("private_key=%s\nlisten_port=0\npublic_key=%s\nallowed_ip=10.99.0.2/32\n",
		hex.EncodeToString(priv[:]), hex.EncodeToString(clientPub[:]))
	if err := dev.IpcSet(cfg); err != nil {
		t.Fatal(err)
	}
	if err := dev.Up(); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	t.Cleanup(func() { close(done); dev.Close() })
	go func() {
		for {
			select {
			case p, ok := <-ch.Inbound:
				if !ok {
					return
				}
				if len(p) >= 20 {
					var a [4]byte
					copy(a[:], p[12:16])
					copy(p[12:16], p[16:20])
					copy(p[16:20], a[:])
				}
				select {
				case ch.Outbound <- p:
				case <-done:
					return
				}
			case <-done:
				return
			}
		}
	}()
	return pub, int(dev.ListenPort())
}

// TestMemorySoakChild is the engine side of TestMemorySoak.
func TestMemorySoakChild(t *testing.T) {
	path := os.Getenv("WANTASTIC_SOAK_SPEC")
	if path == "" {
		t.Skip("run by TestMemorySoak")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var spec soakSpec
	if err := json.Unmarshal(raw, &spec); err != nil {
		t.Fatal(err)
	}

	var peak soakResult
	var peakMu sync.Mutex
	sample := func() {
		var ms runtime.MemStats
		runtime.ReadMemStats(&ms)
		g := runtime.NumGoroutine()
		peakMu.Lock()
		peak.PeakHeapInuseMB = max(peak.PeakHeapInuseMB, float64(ms.HeapInuse)/(1<<20))
		peak.PeakGoSysMB = max(peak.PeakGoSysMB, float64(ms.Sys-ms.HeapReleased)/(1<<20))
		peak.PeakStackMB = max(peak.PeakStackMB, float64(ms.StackInuse)/(1<<20))
		peak.PeakGoroutines = max(peak.PeakGoroutines, g)
		peakMu.Unlock()
	}

	tunFD, hostFD := socketpair(t)
	for _, fd := range []int{tunFD, hostFD} {
		_ = unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_SNDBUF, 1<<20)
		_ = unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVBUF, 1<<20)
	}
	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "embedcore-soak",
		"private_key": spec.ClientPriv,
		"server": map[string]any{
			"endpoint":             "127.0.0.1",
			"port":                 spec.HubPort,
			"public_key":           spec.HubPub,
			"allowed_ips":          []string{"10.99.0.0/16"},
			"persistent_keepalive": 25,
		},
		"interface":            map[string]any{"addresses": []string{"10.99.0.2/32"}, "mtu": 1380},
		"disable_port_mapping": true,
	})
	// A host's budget request, before wt_start as the app sends it.
	if b := os.Getenv("WANTASTIC_SOAK_BUDGET"); b != "" {
		var req map[string]any
		if err := json.Unmarshal([]byte(b), &req); err != nil {
			t.Fatalf("WANTASTIC_SOAK_BUDGET: %v", err)
		}
		req["op"] = "budget"
		raw, _ := json.Marshal(req)
		if out := call(t, string(raw)); out["ok"] != true {
			t.Fatalf("budget %s = %v", raw, out)
		}
	}
	if err := start(string(cfg), tunFD, newStateDir(t)); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer stop()

	var wd *wgdevice.Device
	for deadline := time.Now().Add(20 * time.Second); wd == nil; wd = device.EmbeddedWireGuard() {
		if time.Now().After(deadline) {
			t.Fatal("no WireGuard device")
		}
		time.Sleep(50 * time.Millisecond)
	}
	var ipc strings.Builder
	for _, p := range spec.Peers {
		fmt.Fprintf(&ipc, "public_key=%s\nendpoint=127.0.0.1:%d\nallowed_ip=%s/32\npersistent_keepalive_interval=25\n", p.Pub, p.Port, p.IP)
	}
	if ipc.Len() > 0 {
		if err := wd.IpcSet(ipc.String()); err != nil {
			t.Fatalf("add peers: %v", err)
		}
	}

	// Idle: the tunnel, WUSP warm-up and the keepalives of N peers.
	fmt.Println("SOAK_PHASE IDLE")
	for range 20 {
		time.Sleep(500 * time.Millisecond)
		sample()
	}
	peakMu.Lock()
	peak.IdleHeapInuseMB, peak.IdleGoroutines = peak.PeakHeapInuseMB, peak.PeakGoroutines
	peakMu.Unlock()
	if path := os.Getenv("WANTASTIC_SOAK_HEAP_PROFILE"); path != "" {
		writeHeapProfile(t, path)
	}

	// Traffic: window packets in flight, round robin over the peers (the
	// hub when there are none).
	targets := make([][4]byte, 0, len(spec.Peers))
	for _, p := range spec.Peers {
		targets = append(targets, netip.MustParseAddr(p.IP).As4())
	}
	if len(targets) == 0 {
		targets = append(targets, [4]byte{10, 99, 0, 1})
	}
	const size = 1200
	var sent, received atomic.Uint64
	credits := make(chan struct{}, spec.Window)
	for range spec.Window {
		credits <- struct{}{}
	}
	done := make(chan struct{})
	var workers sync.WaitGroup
	workers.Add(2)
	go func() { // reader: every reply returns a credit
		defer workers.Done()
		buf := make([]byte, 2048)
		_ = unix.SetsockoptTimeval(hostFD, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &unix.Timeval{Usec: 200000})
		for {
			select {
			case <-done:
				return
			default:
			}
			n, err := unix.Read(hostFD, buf)
			if err != nil || n < 4+20 {
				continue
			}
			if buf[4+9] == 17 {
				received.Add(1)
				select {
				case credits <- struct{}{}:
				default:
				}
			}
		}
	}()
	go func() { // writer
		defer workers.Done()
		pkt := make([]byte, 4+size)
		binary.BigEndian.PutUint32(pkt[:4], unix.AF_INET)
		h := pkt[4:]
		h[0], h[8], h[9] = 0x45, 64, 17
		binary.BigEndian.PutUint16(h[2:4], size)
		copy(h[12:16], []byte{10, 99, 0, 2})
		binary.BigEndian.PutUint16(h[20:22], 40000)
		binary.BigEndian.PutUint16(h[22:24], 9)
		binary.BigEndian.PutUint16(h[24:26], size-20)
		lost := time.NewTicker(500 * time.Millisecond)
		defer lost.Stop()
		for i := 0; ; i++ {
			select {
			case <-done:
				return
			case <-credits:
			case <-lost.C:
				// Replace credits of packets lost on the way (queue drops
				// under the pool caps are expected and counted).
				for range spec.Window / 8 {
					select {
					case credits <- struct{}{}:
					default:
					}
				}
				continue
			}
			copy(h[16:20], targets[i%len(targets)][:])
			h[10], h[11] = 0, 0
			binary.BigEndian.PutUint16(h[10:12], ipChecksum(h[:20]))
			if _, err := unix.Write(hostFD, pkt); err == nil {
				sent.Add(1)
			}
		}
	}()
	fmt.Println("SOAK_PHASE TRAFFIC")
	began := time.Now()
	for time.Since(began) < time.Duration(spec.Seconds)*time.Second {
		time.Sleep(250 * time.Millisecond)
		sample()
	}
	if path := os.Getenv("WANTASTIC_SOAK_HEAP_PROFILE"); path != "" {
		writeHeapProfile(t, path+".traffic")
	}
	close(done)
	workers.Wait()
	elapsed := time.Since(began).Seconds()
	fmt.Println("SOAK_PHASE DONE")

	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	var ru unix.Rusage
	_ = unix.Getrusage(unix.RUSAGE_SELF, &ru)
	peakMu.Lock()
	r := peak
	peakMu.Unlock()
	r.Peers = len(spec.Peers)
	r.Seconds = elapsed
	r.Sent, r.Received = sent.Load(), received.Load()
	r.MbitPerSecond = float64(r.Received) * size * 8 / elapsed / 1e6
	r.NumGC = ms.NumGC
	r.GCCPUFraction = ms.GCCPUFraction
	r.SelfMaxRSSMB = float64(ru.Maxrss) / (1 << 20)
	r.ChildGoMaxProcs = runtime.GOMAXPROCS(0)
	r.WireGuardPeers = countPeers(wd)
	b := CurrentBudget()
	r.MemoryLimitMB = float64(b.MemoryLimitMB)
	r.GCPercent = b.GCPercent
	r.QueueOutbound, r.PreallocBuffers, r.MaxSegmentSize = wireguardQueueSizes()
	bb, _ := json.Marshal(b)
	r.BudgetDescriptor = string(bb)
	out, _ := json.Marshal(r)
	fmt.Println(soakMarker + string(out))
	if r.Received == 0 && r.Peers > 0 {
		t.Fatal("no traffic came back")
	}
}

// writeHeapProfile writes the live heap to path (go tool pprof path).
func writeHeapProfile(t *testing.T, path string) {
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := pprof.Lookup("heap").WriteTo(f, 0); err != nil {
		t.Fatal(err)
	}
}

// countPeers counts the peers of the WireGuard device.
func countPeers(wd *wgdevice.Device) int {
	var buf bytes.Buffer
	if err := wd.IpcGetOperation(&buf); err != nil {
		return -1
	}
	return strings.Count(buf.String(), "public_key=")
}
