//go:build linux

package endpoints

import (
	"testing"
	"unsafe"
)

func TestLM75TemperatureTenths(t *testing.T) {
	for _, tc := range []struct {
		high, low byte
		want      int
	}{{52, 0, 520}, {48, 128, 485}, {255, 128, -5}, {0, 0, 0}} {
		if got := temperatureTenths(tc.high, tc.low); got != tc.want {
			t.Errorf("register %02x%02x: got %d, want %d", tc.high, tc.low, got, tc.want)
		}
	}
}

func TestSMBusRequestLayout(t *testing.T) {
	var request smbusRequest
	if unsafe.Offsetof(request.Size) != 4 || unsafe.Offsetof(request.Data) != 8 ||
		unsafe.Sizeof(request) != 8+unsafe.Sizeof(request.Data) {
		t.Fatal("SMBus request layout does not match the Linux i2c-dev ABI")
	}
}

func TestVendorBoardTemp(t *testing.T) {
	const report = " Temperature : Switch(52.0'C) Pon(49.5'C)\r\n"
	for key, want := range map[string]int{"Switch": 520, "Pon": 495} {
		if got, ok := vendorBoardTemp(report, key); !ok || got != want {
			t.Fatal(key, got, ok)
		}
	}
	if _, ok := vendorBoardTemp("Temperature : Switch(NaN'C)", "Switch"); ok {
		t.Fatal("accepted invalid sensor value")
	}
}
