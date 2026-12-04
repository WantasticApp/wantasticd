package device

import (
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"testing"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/device/wireguard-go/conn/bindtest"
	wg "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/device/wireguard-go/tun/tuntest"
	"wantastic-agent/internal/exitnode"
)

// v6OffCtl is a host with IPv6 switched off: adding the exit's IPv6 alias
// fails, as netsh does with IPv6 unbound or netlink with disable_ipv6=1.
type v6OffCtl struct {
	refusingCtl
	adds int
}

func (c *v6OffCtl) AddrAdd(string, netip.Prefix) error {
	c.adds++
	return errors.New("IPv6 is disabled on this interface")
}

// An IPv6 grant from the exit on a host that cannot take the IPv6 alias
// still activates the exit, IPv4 only with IPv6 blocked (v1.0.100), and
// does not try the alias again on every pass.
func TestExitIPv6AliasFailureFallsBackToIPv4(t *testing.T) {
	stub := &v6OffCtl{refusingCtl: refusingCtl{t}}
	oldCtl := ctl
	ctl = stub
	t.Cleanup(func() { ctl = oldCtl })

	dev := wg.NewDevice(tuntest.NewChannelTUN().TUN(), bindtest.NewChannelBinds()[0], wg.NewLogger(wg.LogLevelSilent, ""))
	defer dev.Close()
	serverKey := make([]byte, 32)
	serverKey[31] = 1
	exitKey := make([]byte, 32)
	exitKey[31] = 2
	serverHex, exitHex := hex.EncodeToString(serverKey), hex.EncodeToString(exitKey)
	if err := dev.IpcSet(fmt.Sprintf("private_key=%s\n"+
		"public_key=%s\nendpoint=203.0.113.7:51820\nallowed_ip=10.6.85.96/27\n"+
		"public_key=%s\nendpoint=198.51.100.4:41000\nallowed_ip=10.6.85.100/32\n",
		strings.Repeat("11", 32), serverHex, exitHex)); err != nil {
		t.Fatal(err)
	}

	var cmds []string
	e := &exitEngine{
		d: &Device{
			config: &config.Config{
				Server:    config.Server{PublicKey: base64.StdEncoding.EncodeToString(serverKey), Endpoint: "203.0.113.7:51820"},
				Interface: config.Interface{Addresses: []netip.Prefix{netip.MustParsePrefix("10.6.85.98/32")}, MTU: 1420},
			},
			device:  dev,
			tunName: "wt0",
		},
		host: exitnode.Host{
			OS: "linux",
			Run: func(c exitnode.Cmd) ([]byte, error) {
				cmds = append(cmds, c.String())
				return nil, nil
			},
			ReadFile: func(string) ([]byte, error) {
				return []byte("Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n" +
					"eth0\t00000000\t0100A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n"), nil
			},
			WriteFile: func(string, []byte) error { return nil },
			Exists:    func(string) bool { return false },
		},
		statePath:   t.TempDir() + "/exit.json",
		granted:     true,
		grantedIPv6: true,
	}
	e.st.Use = "10.6.85.100"
	dp := &wg.DiscoveredPeer{PublicKey: wg.NoisePublicKey(exitKey)}

	if err := e.activateLocked(dp, e.ipcPeers()); err != nil {
		t.Fatalf("activation failed on an IPv6-less host: %v", err)
	}
	if stub.adds != 1 || e.st.ClientIPv6.IsValid() || e.grantedIPv6 {
		t.Fatalf("alias tries %d, client IPv6 %v, still granted %v", stub.adds, e.st.ClientIPv6, e.grantedIPv6)
	}
	if p := e.ipcPeers()[exitHex]; !contains(p.allowedIPs, "0.0.0.0/0") || contains(p.allowedIPs, exitnode.ExitIPv6Internet) {
		t.Fatalf("exit peer allowed IPs %v, want IPv4 only", p.allowedIPs)
	}
	for _, r := range e.st.Routes {
		if r.Kind == exitnode.RouteTunnel && r.Dst.Addr().Is6() {
			t.Fatalf("IPv6 tunnel route %v installed without an IPv6 address", r)
		}
	}
	want := exitnode.PlanClientRoutes(exitnode.ClientPlan{BlockIPv6: true})
	blocked := 0
	for _, w := range want {
		for _, r := range e.st.Routes {
			if r == w && r.Dst.Addr().Is6() {
				blocked++
			}
		}
	}
	if blocked == 0 {
		t.Fatalf("IPv6 not blocked: routes %v", e.st.Routes)
	}

	// The next pass neither retries the alias nor fails.
	if err := e.activateLocked(dp, e.ipcPeers()); err != nil || stub.adds != 1 {
		t.Fatalf("second pass: %v, alias tries %d", err, stub.adds)
	}
}
