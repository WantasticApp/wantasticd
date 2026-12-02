//go:build darwin

package embedcore

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"slices"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
	"golang.org/x/sys/unix"

	"wantastic-agent/internal/device/wireguard-go/tun/netstack"
)

// TestEmbeddedTUNLaterAndSwap starts the core with the TUN to come (fd -1,
// as on Android), hands it a TUN, then a second one while the tunnel runs:
// traffic with the hub flows on each, the WireGuard session survives the
// swap (no new handshake), the replaced fd is closed, and stop closes the
// current one.
func TestEmbeddedTUNLaterAndSwap(t *testing.T) {
	clientPriv, clientPub := newKey(t)
	hubPub, hubPort, hubNet := startHub(t, clientPub)
	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "embedcore-swap-test",
		"private_key": base64.StdEncoding.EncodeToString(clientPriv[:]),
		"server": map[string]any{
			"endpoint":             "127.0.0.1",
			"port":                 hubPort,
			"public_key":           base64.StdEncoding.EncodeToString(hubPub[:]),
			"allowed_ips":          []string{"10.99.0.0/24"},
			"persistent_keepalive": 1,
		},
		"interface":            map[string]any{"addresses": []string{"10.99.0.2/32"}, "mtu": 1380},
		"disable_port_mapping": true,
	})
	if err := SetTUN(3); err == nil {
		t.Fatal("SetTUN without a running core succeeded")
	}
	if err := Start(string(cfg), -1, newStateDir(t)); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer Stop()
	if st := call(t, `{"op":"status"}`); st["ok"] != true || st["device_running"] != true {
		t.Fatalf("status with no TUN = %v", st)
	}
	if got := strs(settings(t)["included_routes"]); !slices.Equal(got, []string{"10.99.0.0/24"}) {
		t.Fatalf("settings with no TUN: routes %v", got)
	}

	// The core owns the fds it is handed; the test keeps the host sides.
	pair := func() (core, host int) {
		fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { unix.Close(fds[1]) })
		return fds[0], fds[1]
	}
	tunA, hostA := pair()
	if err := SetTUN(tunA); err != nil {
		t.Fatalf("SetTUN: %v", err)
	}
	pingThrough(t, hubNet, hostA, 1)
	hs := hubHandshake(t)

	tunB, hostB := pair()
	if err := SetTUN(tunB); err != nil {
		t.Fatalf("second SetTUN: %v", err)
	}
	if _, err := unix.FcntlInt(uintptr(tunA), unix.F_GETFD, 0); !errors.Is(err, unix.EBADF) {
		t.Fatalf("the replaced TUN fd is still open (%v)", err)
	}
	pingThrough(t, hubNet, hostB, 2)
	if now := hubHandshake(t); now != hs {
		t.Fatalf("the swap made a new handshake: %v, then %v", hs, now)
	}

	Stop()
	if _, err := unix.FcntlInt(uintptr(tunB), unix.F_GETFD, 0); !errors.Is(err, unix.EBADF) {
		t.Fatalf("stop left the core's TUN fd open (%v)", err)
	}
}

// pingThrough has the hub ping 10.99.0.2 and answers through the host side
// of the TUN fd: the echo request comes out of the TUN and the reply goes in.
func pingThrough(t *testing.T, hubNet *netstack.Net, hostFD int, seq int) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	ping, err := hubNet.DialContext(ctx, "ping4", "10.99.0.2")
	if err != nil {
		t.Fatal(err)
	}
	defer ping.Close()
	echo, _ := (&icmp.Message{Type: ipv4.ICMPTypeEcho, Body: &icmp.Echo{ID: 9, Seq: seq, Data: []byte("swap")}}).Marshal(nil)
	replied := make(chan error, 1)
	var once sync.Once
	go func() {
		buf := make([]byte, 1500)
		for ctx.Err() == nil {
			_ = ping.SetReadDeadline(time.Now().Add(time.Second))
			n, err := ping.Read(buf)
			if err != nil {
				var ne net.Error
				if errors.As(err, &ne) && ne.Timeout() {
					_, _ = ping.Write(echo)
				}
				continue
			}
			if m, err := icmp.ParseMessage(1, buf[:n]); err == nil && m.Type == ipv4.ICMPTypeEchoReply {
				once.Do(func() { replied <- nil })
				return
			}
		}
		once.Do(func() { replied <- ctx.Err() })
	}()
	if _, err := ping.Write(echo); err != nil {
		t.Fatal(err)
	}
	pkt := readEcho(t, ctx, hostFD)
	if _, err := unix.Write(hostFD, echoReply(pkt)); err != nil {
		t.Fatal(err)
	}
	if err := <-replied; err != nil {
		t.Fatalf("ping %d: no echo reply at the hub: %v", seq, err)
	}
}

// hubHandshake returns the unix time of the last handshake with the hub.
func hubHandshake(t *testing.T) float64 {
	t.Helper()
	st := call(t, `{"op":"status"}`)
	hs, _ := st["hub_last_handshake"].(float64)
	if hs == 0 {
		t.Fatalf("no hub handshake in status: %v", st)
	}
	return hs
}
