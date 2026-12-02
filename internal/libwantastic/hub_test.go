package main

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/netip"
	"os"
	"testing"
	"time"

	"golang.org/x/crypto/curve25519"

	"wantastic-agent/internal/device/wireguard-go/conn"
	wgdevice "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/device/wireguard-go/tun/netstack"
)

// The hub stand-in of internal/embedcore's tests, for the C harness.

func newKey(t *testing.T) (priv, pub [32]byte) {
	t.Helper()
	if _, err := rand.Read(priv[:]); err != nil {
		t.Fatal(err)
	}
	priv[0] &= 248
	priv[31] = priv[31]&127 | 64
	curve25519.ScalarBaseMult(&pub, &priv)
	return priv, pub
}

// startHub runs a plain WireGuard peer on a userspace stack at 10.99.0.1,
// standing in for the Wantastic hub: it accepts the client 10.99.0.2.
func startHub(t *testing.T, clientPub [32]byte) (pub [32]byte, port int, ns *netstack.Net) {
	t.Helper()
	priv, pub := newKey(t)
	tdev, ns, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.99.0.1")}, nil, 1380)
	if err != nil {
		t.Fatal(err)
	}
	hub := wgdevice.NewDevice(tdev, conn.NewDefaultBind(), wgdevice.NewLogger(wgdevice.LogLevelSilent, "hub "))
	t.Cleanup(hub.Close)
	cfg := fmt.Sprintf("private_key=%s\nlisten_port=0\npublic_key=%s\nallowed_ip=10.99.0.2/32\n",
		hex.EncodeToString(priv[:]), hex.EncodeToString(clientPub[:]))
	if err := hub.IpcSet(cfg); err != nil {
		t.Fatal(err)
	}
	if err := hub.Up(); err != nil {
		t.Fatal(err)
	}
	return pub, int(hub.ListenPort()), ns
}

// newStateDir is a core state directory that tolerates WUSP writing into it
// for a moment after stop.
func newStateDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "libwantastic-state-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		for i := 0; i < 50; i++ {
			if os.RemoveAll(dir) == nil {
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
	})
	return dir
}
