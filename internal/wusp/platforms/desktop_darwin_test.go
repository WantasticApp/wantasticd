//go:build darwin

package platforms

import (
	"context"
	"errors"
	"net"
	"path/filepath"
	"testing"
	"unsafe"

	"golang.org/x/sys/unix"

	"wantastic-agent/internal/wusp"
)

// TestDesktopProbeLive reads this machine and checks the result is complete
// and passes the data-model schema.
func TestDesktopProbeLive(t *testing.T) {
	if testing.Short() {
		t.Skip("reads the real system")
	}
	snap := newDesktopProbe(defaultCommandRunner).collect(context.Background())
	if snap == nil {
		t.Fatal("no snapshot")
	}
	t.Logf("%s %s / %s / %s / serial %q / %d interfaces / %d Wi-Fi / zone %s",
		snap.Manufacturer, snap.ModelName, snap.Description, snap.ProcessorModel, snap.SerialNumber, len(snap.Interfaces), len(snap.WiFi), snap.TimeZone)
	if snap.SoftwareVersion == "" || snap.ModelName == "" || snap.Description == "" {
		t.Errorf("identity missing: %+v", snap)
	}
	if snap.MemTotalKiB == 0 || snap.MemFreeKiB == 0 || snap.UptimeSeconds <= 0 {
		t.Errorf("memory/uptime missing: total=%d free=%d uptime=%d", snap.MemTotalKiB, snap.MemFreeKiB, snap.UptimeSeconds)
	}
	if len(snap.Interfaces) == 0 || snap.TimeZone == "" || snap.Hostname == "" {
		t.Errorf("interfaces/zone/hostname missing")
	}
	counted := false
	for _, info := range snap.Interfaces {
		counted = counted || info.StatsKnown && info.Stats.BytesReceived > 0
	}
	if !counted {
		t.Error("no interface reported traffic counters")
	}

	runner := func(context.Context, string, ...string) ([]byte, error) { return nil, errors.New("not run in tests") }
	b := newHostBackend(KindMacOS, Options{CommandRunner: runner, StatePath: filepath.Join(t.TempDir(), "state.json")})
	if err := wusp.ValidateMessageFast(b.collectDesktop(context.Background(), snap)); err != nil {
		t.Fatalf("live desktop fields fail validation: %v", err)
	}
}

// TestEmbeddedDesktopProbe reads this machine the way the app extension
// does, with no subprocess, and checks the in-process reads against the
// tools the daemon runs.
func TestEmbeddedDesktopProbe(t *testing.T) {
	if testing.Short() {
		t.Skip("reads the real system")
	}
	p := newEmbeddedDesktopProbe().(*macProbe)
	snap := p.collect(context.Background())
	if snap.SoftwareVersion == "" || snap.ModelNumber == "" || snap.Hostname == "" || snap.TimeZone == "" || len(snap.Interfaces) == 0 {
		t.Errorf("in-process identity missing: %+v", snap)
	}
	if snap.SerialNumber != "" || snap.ComputerName != "" || snap.Time.Known || snap.WiFi != nil {
		t.Errorf("fields with no in-process source were filled: %+v", snap)
	}
	// Left out because the App Store data declaration does not list them.
	if snap.ProcessorModel != "" || snap.MemTotalKiB != 0 || snap.MemFreeKiB != 0 || snap.UptimeSeconds != 0 || len(snap.NTPServers) != 0 {
		t.Errorf("undeclared hardware or usage fields were filled: %+v", snap)
	}
	for name, iface := range snap.Interfaces {
		if iface.StatsKnown {
			t.Errorf("%s: traffic counters filled in process: %+v", name, iface)
		}
	}

	// The same Wi-Fi ports as networksetup, and counters that agree with
	// netstat (read just before, so ours can only be larger).
	want := map[string]bool{}
	for dev, port := range parseHardwarePorts(string(mustRun(t, "networksetup", "-listallhardwareports"))) {
		if port == "Wi-Fi" {
			want[dev] = true
		}
	}
	got := macWiFiPorts()
	if len(got) != len(want) {
		t.Errorf("Wi-Fi ports %v, networksetup %v", got, want)
	}
	for dev := range got {
		if !want[dev] {
			t.Errorf("%s is not a Wi-Fi port for networksetup", dev)
		}
	}
	netstat := parseNetstatIBN(string(mustRun(t, "netstat", "-ibn")))
	ifaces, _ := net.Interfaces()
	ours := macInterfaceCounters(ifaces)
	for name, n := range netstat {
		o, ok := ours[name]
		if !ok {
			continue // gone in between
		}
		if o.BytesReceived < n.BytesReceived || o.PacketsSent < n.PacketsSent || o.BytesReceived > n.BytesReceived+1<<30 {
			t.Errorf("%s: in-process %+v, netstat %+v", name, o, n)
		}
	}

	b := newHostBackend(KindMacOS, Options{Embedded: true, StatePath: filepath.Join(t.TempDir(), "state.json")})
	if err := wusp.ValidateMessageFast(b.collectDesktop(context.Background(), snap)); err != nil {
		t.Fatalf("in-process desktop fields fail validation: %v", err)
	}
}

func TestParseIfmibData(t *testing.T) {
	b := make([]byte, ifmibDataOffset+int(unsafe.Sizeof(unix.IfData64{})))
	copy(b, "en0")
	d := (*unix.IfData64)(unsafe.Pointer(&b[ifmibDataOffset]))
	d.Ipackets, d.Ibytes, d.Opackets, d.Obytes, d.Ierrors, d.Oerrors = 7, 46002658290, 9, 29516553339, 1, 2
	c, ok := parseIfmibData(b)
	if !ok || c.PacketsReceived != 7 || c.BytesReceived != 46002658290 || c.PacketsSent != 9 ||
		c.BytesSent != 29516553339 || c.ErrorsReceived != 1 || c.ErrorsSent != 2 {
		t.Fatalf("counters = %+v", c)
	}
	if _, ok := parseIfmibData(b[:len(b)-1]); ok {
		t.Fatal("a short record parsed")
	}
}

func mustRun(t *testing.T, name string, args ...string) []byte {
	t.Helper()
	out, err := defaultCommandRunner(context.Background(), name, args...)
	if err != nil {
		t.Skipf("%s: %v", name, err)
	}
	return out
}
