//go:build (darwin || windows || (linux && cgo && (amd64 || arm64))) && !nosystray

package runner

import (
	"context"
	"strings"
	"testing"
	"time"

	"wantastic-agent/internal/agent"
	"wantastic-agent/internal/device"
)

func TestTrayPublicIPShedsPreviousExit(t *testing.T) {
	st := &agent.StatusResponse{PubKey: "this-device", TunnelStartedAt: 1}
	now := time.Unix(100, 0)
	cache := trayIPCache{key: trayEgress(st), ip: "1.2.3.4", busy: true, result: make(chan trayIPResult, 1)}
	cache.result <- trayIPResult{generation: cache.generation, ip: "1.2.3.4"}
	st.ExitNodeState = &device.ExitNodeStatus{Using: &device.ExitUse{IP: "10.0.0.2", State: "active", Since: 99}}
	if ip := cache.refresh(context.Background(), st, now, false); ip != "" {
		t.Fatalf("displays stale IP %s after switching routes", ip)
	}
	ip, err := readTrayPublicIP(strings.NewReader("fl=test\nip=2.3.4.5\ncolo=test\n"))
	if err != nil || ip != "2.3.4.5" {
		t.Fatalf("public IP = %q, err = %v", ip, err)
	}
	cache.result <- trayIPResult{generation: cache.generation, ip: ip}
	if got := cache.refresh(context.Background(), st, now, false); got != ip {
		t.Fatalf("current exit IP = %q, want %q", got, ip)
	}
}
