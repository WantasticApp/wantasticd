package agent

import (
	"context"
	"net"
	"net/netip"
	"os"
	"sync"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
	"golang.org/x/net/ipv6"

	"wantastic-agent/internal/wifiprobe"
)

// tunnelPingDial opens an ICMP echo socket to an address inside the tunnel
// ("ping4"/"ping6" and a bare IP), as device.DialTunnel does.
type tunnelPingDial func(ctx context.Context, network, address string) (net.Conn, error)

// netstackProbe is probeFunc for a tunnel on the userspace netstack, where
// the host's ICMP sockets have no route into the tunnel. It mirrors
// wifiprobe.Probe: Count echoes per target, Interval apart, then Timeout for
// late replies.
func netstackProbe(dial tunnelPingDial) func(context.Context, []netip.Addr, wifiprobe.Options) (map[netip.Addr]wifiprobe.Result, error) {
	return func(ctx context.Context, targets []netip.Addr, o wifiprobe.Options) (map[netip.Addr]wifiprobe.Result, error) {
		if o.Count <= 0 {
			o.Count = 1
		}
		out := make(map[netip.Addr]wifiprobe.Result, len(targets))
		var mu sync.Mutex
		var wg sync.WaitGroup
		for _, target := range targets {
			wg.Add(1)
			go func(target netip.Addr) {
				defer wg.Done()
				res := pingOverTunnel(ctx, dial, target, o)
				mu.Lock()
				out[target] = res
				mu.Unlock()
			}(target)
		}
		wg.Wait()
		return out, nil
	}
}

func pingOverTunnel(ctx context.Context, dial tunnelPingDial, target netip.Addr, o wifiprobe.Options) wifiprobe.Result {
	res := wifiprobe.Result{Sent: o.Count}
	network, proto := "ping4", 1
	var echoType, replyType icmp.Type = ipv4.ICMPTypeEcho, ipv4.ICMPTypeEchoReply
	if target.Unmap().Is6() {
		network, proto = "ping6", 58
		echoType, replyType = ipv6.ICMPTypeEchoRequest, ipv6.ICMPTypeEchoReply
	}
	conn, err := dial(ctx, network, target.Unmap().String())
	if err != nil {
		res.Sent = 0
		return res
	}
	defer conn.Close()

	var mu sync.Mutex
	sentAt := make(map[int]time.Time, o.Count)
	rtts := make([]time.Duration, 0, o.Count)
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		buf := make([]byte, 1500)
		for {
			n, err := conn.Read(buf)
			if err != nil {
				return
			}
			now := time.Now()
			msg, err := icmp.ParseMessage(proto, buf[:n])
			if err != nil || msg.Type != replyType {
				continue
			}
			echo, ok := msg.Body.(*icmp.Echo)
			if !ok {
				continue
			}
			mu.Lock()
			if t, ok := sentAt[echo.Seq]; ok {
				rtts = append(rtts, now.Sub(t))
				delete(sentAt, echo.Seq)
			}
			mu.Unlock()
		}
	}()

	id := os.Getpid() & 0xffff
send:
	for seq := 0; seq < o.Count; seq++ {
		if seq > 0 {
			select {
			case <-ctx.Done():
				res.Sent = seq
				break send
			case <-time.After(o.Interval):
			}
		}
		b, err := (&icmp.Message{Type: echoType, Body: &icmp.Echo{ID: id, Seq: seq, Data: []byte("wantastic-ping")}}).Marshal(nil)
		if err != nil {
			continue
		}
		mu.Lock()
		sentAt[seq] = time.Now()
		mu.Unlock()
		_, _ = conn.Write(b)
	}
	select {
	case <-ctx.Done():
	case <-time.After(o.Timeout):
	}
	conn.Close() // unblocks the reader
	<-readDone

	mu.Lock()
	defer mu.Unlock()
	res.Received = len(rtts)
	if len(rtts) == 0 {
		return res
	}
	var sum, jitter time.Duration
	res.Min, res.Max = rtts[0], rtts[0]
	for i, r := range rtts {
		sum += r
		res.Min, res.Max = min(res.Min, r), max(res.Max, r)
		if i > 0 {
			d := r - rtts[i-1]
			if d < 0 {
				d = -d
			}
			jitter += d
		}
	}
	res.Avg = sum / time.Duration(len(rtts))
	if len(rtts) > 1 {
		res.Jitter = jitter / time.Duration(len(rtts)-1)
	}
	return res
}
