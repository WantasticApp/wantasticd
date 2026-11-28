//go:build linux

package modem

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestQManagerSnapshotFreshRegisteredSignal(t *testing.T) {
	path := filepath.Join(t.TempDir(), "qmi.json")
	data := `{"v":1,"qmi_mono":100,"qmi_state":"up","registered":true,"data":{"signal":{"lte":{"rsrp":{"value":-91},"rsrq":{"value":-12},"rssi":{"value":-69},"sinr":{"value":18}}}}}`
	if err := os.WriteFile(path, []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	sig, ok := readQManagerSignalFrom(path, 104)
	if !ok || sig.RSRP != -91 || sig.RSRQ != -12 || sig.RSSI != -69 || sig.SINR != 18 || sig.Bars == 0 {
		t.Fatalf("unexpected QMI signal: %+v, ok=%v", sig, ok)
	}
	for name, changed := range map[string]string{
		"unregistered":  strings.Replace(data, `"registered":true`, `"registered":false`, 1),
		"down":          strings.Replace(data, `"qmi_state":"up"`, `"qmi_state":"down"`, 1),
		"nr_signal":     strings.Replace(data, `"lte":{`, `"nr":{"rsrp":{"value":-95}},"lte":{`, 1),
		"missing_value": strings.Replace(data, `"value":-91`, `"value":null`, 1),
	} {
		if err := os.WriteFile(path, []byte(changed), 0600); err != nil {
			t.Fatal(err)
		}
		_, ok := readQManagerSignalFrom(path, 104)
		if name != "missing_value" && ok {
			t.Fatalf("accepted %s snapshot", name)
		}
	}
	if err := os.WriteFile(path, []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	if _, ok := readQManagerSignalFrom(path, 106); ok {
		t.Fatal("accepted stale QMI snapshot")
	}
}

func TestQManagerSnapshotTargetsBuiltInModem(t *testing.T) {
	for path, want := range map[string]bool{
		"rmnet_data1":  true,
		"/dev/ttyOUT2": true,
		"/dev/ttyUSB2": false,
		"wwan0":        false,
	} {
		if got := isQManagerModemPath(path); got != want {
			t.Errorf("isQManagerModemPath(%q) = %v, want %v", path, got, want)
		}
	}
}

func BenchmarkQManagerSignalSnapshot(b *testing.B) {
	path := filepath.Join(b.TempDir(), "qmi.json")
	data := `{"v":1,"qmi_mono":100,"qmi_state":"up","registered":true,"data":{"signal":{"lte":{"rsrp":{"value":-91},"rsrq":{"value":-12},"rssi":{"value":-69},"sinr":{"value":18}}}}}`
	if err := os.WriteFile(path, []byte(data), 0600); err != nil {
		b.Fatal(err)
	}
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		if _, ok := readQManagerSignalFrom(path, 100); !ok {
			b.Fatal("snapshot unavailable")
		}
	}
}
