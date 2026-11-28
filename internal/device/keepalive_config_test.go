package device

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"strings"
	"testing"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/device/wireguard-go/conn/bindtest"
	wg "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
)

func TestServerKeepaliveUsesEnrollmentSetting(t *testing.T) {
	for _, tc := range []struct{ configured, want int }{{25, 25}, {45, 45}, {0, 25}, {-1, 25}} {
		t.Run(fmt.Sprintf("configured_%d", tc.configured), func(t *testing.T) {
			wgdev := wg.NewDevice(tuntest.NewChannelTUN().TUN(), bindtest.NewChannelBinds()[0], wg.NewLogger(wg.LogLevelSilent, ""))
			defer wgdev.Close()
			cfg := &config.Config{
				PrivateKey: base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{1}, 32)),
				Server: config.Server{
					Endpoint: "127.0.0.1", Port: 51820,
					PublicKey:           base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{2}, 32)),
					PersistentKeepalive: tc.configured,
				},
			}
			d := &Device{config: cfg, device: wgdev}
			if err := d.applyConfig(); err != nil {
				t.Fatal(err)
			}
			got, err := wgdev.IpcGet()
			if err != nil {
				t.Fatal(err)
			}
			want := fmt.Sprintf("persistent_keepalive_interval=%d", tc.want)
			if !strings.Contains(got, want) {
				t.Fatalf("WireGuard config missing %s:\n%s", want, got)
			}
		})
	}
}
