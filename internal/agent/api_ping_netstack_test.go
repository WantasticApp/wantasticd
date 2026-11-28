package agent

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"testing"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"

	virtstack "wantastic-agent/internal/device/wireguard-go/tun/netstack"
	"wantastic-agent/internal/wifiprobe"
)

// Opening an ICMP socket through the userspace stack must work. A stack's
// treatment of ICMP sent to its own address is not a stable echo responder.
func TestNetstackProbeOpensPingSocket(t *testing.T) {
	self := netip.MustParseAddr("10.255.255.40")
	dev, ns, err := virtstack.CreateNetTUN([]netip.Addr{self}, nil, 1420)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, err := ns.DialContext(ctx, "ping4", self.String())
	if err != nil {
		t.Fatal(err)
	}
	conn.Close()
}

// A controlled ICMP peer verifies echo matching and RTT accounting without
// depending on the userspace stack's local-address loopback behavior.
func TestNetstackProbeEchoAccounting(t *testing.T) {
	self := netip.MustParseAddr("10.255.255.40")
	dial := func(_ context.Context, network, address string) (net.Conn, error) {
		if network != "ping4" || address != self.String() {
			t.Fatalf("probe dialed %s %s", network, address)
		}
		client, server := net.Pipe()
		go func() {
			defer server.Close()
			buf := make([]byte, 1500)
			for {
				n, err := server.Read(buf)
				if err != nil {
					return
				}
				msg, err := icmp.ParseMessage(1, buf[:n])
				if err != nil {
					return
				}
				reply, err := (&icmp.Message{Type: ipv4.ICMPTypeEchoReply, Body: msg.Body}).Marshal(nil)
				if err != nil {
					return
				}
				// Keep the synthetic RTT above coarse Windows clock ticks.
				time.Sleep(20 * time.Millisecond)
				if _, err := server.Write(reply); err != nil {
					return
				}
			}
		}()
		return client, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	res, err := netstackProbe(dial)(ctx, []netip.Addr{self}, wifiprobe.Options{Count: 3, Interval: 20 * time.Millisecond, Timeout: 100 * time.Millisecond})
	if err != nil {
		t.Fatal(err)
	}
	r := res[self]
	if r.Sent != 3 || r.Received != 3 || r.Avg <= 0 {
		t.Fatalf("unexpected result: %+v", r)
	}
}

type dialingUSPTransport struct {
	fakeUSPTransport
	dialed chan string
}

func (d *dialingUSPTransport) DialContext(_ context.Context, _, address string) (net.Conn, error) {
	d.dialed <- address
	return nil, errors.New("refused by test")
}

// USP transfers dial through the device so tunnel URLs work on the netstack.
func TestTransferHTTPClientDialsThroughTransport(t *testing.T) {
	tr := &dialingUSPTransport{dialed: make(chan string, 4)}
	client := newTransferHTTPClient(tr)
	_, err := client.Get("http://10.255.255.33:8080/file")
	if err == nil {
		t.Fatal("expected the test dialer's error")
	}
	select {
	case got := <-tr.dialed:
		if got != "10.255.255.33:8080" {
			t.Fatalf("dialed %q", got)
		}
	default:
		t.Fatal("transport dialer was not used")
	}
	if c := newTransferHTTPClient(&fakeUSPTransport{}); c.Transport != nil {
		t.Fatal("plain transport should keep the default HTTP transport")
	}
}
