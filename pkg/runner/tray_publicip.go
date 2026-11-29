//go:build (darwin || windows || (linux && cgo && (amd64 || arm64))) && !nosystray

package runner

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"time"

	"wantastic-agent/internal/agent"
)

const trayPublicIPURL = "https://get.wantastic.app/cdn-cgi/trace"

type trayEgressKey struct {
	tunnelStarted int64
	device        string
	exitIP        string
	exitSince     int64
}

func trayEgress(st *agent.StatusResponse) trayEgressKey {
	key := trayEgressKey{device: st.PubKey, tunnelStarted: st.TunnelStartedAt}
	if st.ExitNodeState != nil {
		if exit := st.ExitNodeState.Using; exit != nil && exit.State == "active" {
			key.exitIP, key.exitSince = exit.IP, exit.Since
		}
	}
	return key
}

type trayIPResult struct {
	generation uint64
	ip         string
}

// trayIPCache is used under the tray refresh lock. The lookup runs outside
// that lock and an old result cannot replace the IP after an exit switch.
type trayIPCache struct {
	key        trayEgressKey
	generation uint64
	next       time.Time
	ip         string
	busy       bool
	result     chan trayIPResult
}

func (c *trayIPCache) refresh(ctx context.Context, st *agent.StatusResponse, now time.Time, probe bool) string {
	if c.result == nil {
		c.result = make(chan trayIPResult, 1)
	}
	var key trayEgressKey
	if st != nil {
		key = trayEgress(st)
	}
	if c.key != key {
		c.key, c.next, c.ip = key, time.Time{}, ""
		c.generation++
	}
	select {
	case result := <-c.result:
		c.busy = false
		if result.generation == c.generation {
			if result.ip != "" {
				c.ip = result.ip
			} else {
				c.next = now.Add(time.Minute)
			}
		}
	default:
	}
	if st != nil && probe && !c.busy && !now.Before(c.next) {
		c.busy = true
		c.next = now.Add(5 * time.Minute)
		generation := c.generation
		go func() {
			ip, _ := lookupTrayPublicIP(ctx)
			c.result <- trayIPResult{generation: generation, ip: ip}
		}()
	}
	return c.ip
}

func lookupTrayPublicIP(ctx context.Context) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, trayPublicIPURL, nil)
	if err != nil {
		return "", err
	}
	// IPv4 follows the jumpto route on older exit nodes too. A fresh socket
	// and no HTTP proxy ensure the result follows the current system route.
	dialer := &net.Dialer{}
	transport := &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(ctx context.Context, _, address string) (net.Conn, error) {
			return dialer.DialContext(ctx, "tcp4", address)
		},
	}
	client := &http.Client{
		Transport:     transport,
		Timeout:       3 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("public IP lookup returned HTTP %d", resp.StatusCode)
	}
	return readTrayPublicIP(resp.Body)
}

func readTrayPublicIP(r io.Reader) (string, error) {
	scanner := bufio.NewScanner(io.LimitReader(r, 4096))
	for scanner.Scan() {
		address, ok := strings.CutPrefix(scanner.Text(), "ip=")
		if !ok {
			continue
		}
		ip, err := netip.ParseAddr(strings.TrimSpace(address))
		if err == nil && ip.Is4() && ip.IsGlobalUnicast() && !ip.IsPrivate() {
			return ip.String(), nil
		}
		break
	}
	return "", fmt.Errorf("public IP lookup returned no IPv4 address")
}
