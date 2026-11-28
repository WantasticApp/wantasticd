package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"time"

	"wantastic-agent/internal/agent"
	"wantastic-agent/internal/wusp"
)

// defaultCORSOrigin is the OLT web UI origin used when -cors-origin is empty.
const defaultCORSOrigin = "http://192.168.100.100"

// relayTimeout bounds one relayed IPC call; connect can take a while.
const relayTimeout = 25 * time.Second

// pingRelayTimeout bounds a relayed /api/ping: the agent caps one ping run
// at 60 s (pingMaxDuration) plus a 5 s grace, so relayTimeout is too short.
const pingRelayTimeout = 70 * time.Second

// proxyBridge relays a curated subset of this process's agent IPC API
// (127.0.0.1:<bound port>) to browser pages on the OLT web UI. Read-only
// routes are CORS-allowlisted to the OLT origin; state-changing routes are
// accepted only when the request's Origin equals that origin exactly, and are
// relayed with the agent's control header (and without the Origin), so
// arbitrary websites cannot drive the agent.
type proxyBridge struct {
	// agentBase returns the IPC base URL (e.g. http://127.0.0.1:9035) of the
	// agent in this process, or "" before it has started. It is resolved per
	// request: a second agent on the same host binds a different port.
	agentBase func() string
	// telemetry returns the running agent's cached WUSP data model; started
	// is false before the agent runs.
	telemetry  func() (msg *wusp.Message, started bool)
	corsOrigin string // e.g. http://192.168.100.100
	client     *http.Client
	// slowClient relays long-running read-only calls (ping).
	slowClient *http.Client
}

func newProxyBridge(agentBase func() string, telemetry func() (*wusp.Message, bool), corsOrigin string) *proxyBridge {
	return &proxyBridge{
		agentBase:  agentBase,
		telemetry:  telemetry,
		corsOrigin: corsOrigin,
		client:     &http.Client{Timeout: relayTimeout},
		slowClient: &http.Client{Timeout: pingRelayTimeout},
	}
}

// register wires the bridge endpoints into the onboarding mux.
func (b *proxyBridge) register(mux *http.ServeMux) {
	mux.HandleFunc("/api/agent/status", b.relay(http.MethodGet, "/api/status", false))
	mux.HandleFunc("/api/agent/state/toggle", b.relay(http.MethodPost, "/api/state/toggle", true))
	mux.HandleFunc("/api/agent/connect", b.relay(http.MethodPost, "/api/connect", true))
	mux.HandleFunc("/api/agent/disconnect", b.relay(http.MethodPost, "/api/disconnect", true))
	mux.HandleFunc("/api/agent/exitnode/toggle", b.relay(http.MethodPost, "/api/exitnode/toggle", true))
	mux.HandleFunc("/api/agent/exitnode/offer", b.relay(http.MethodPost, "/api/exitnode/offer", true))
	mux.HandleFunc("/api/agent/localaccess", b.relay(http.MethodPost, "/api/localaccess", true))
	// The agent has no reconnect endpoint: the bridge runs disconnect then
	// connect upstream.
	mux.HandleFunc("/api/agent/reconnect", b.handleReconnect)
	// Read-only ICMP probe of tunnel peers (target/count/interval/timeout
	// query passthrough); it can run up to ~60 s.
	mux.HandleFunc("/api/agent/ping", b.relayWith(http.MethodGet, "/api/ping", false, b.slowClient))
	mux.HandleFunc("/api/wusp/telemetry", b.handleTelemetry)
}

// relay proxies one IPC endpoint (JSON passthrough). Control routes require
// the exact allowed Origin and are relayed with the agent control header.
func (b *proxyBridge) relay(method, path string, control bool) http.HandlerFunc {
	return b.relayWith(method, path, control, b.client)
}

// relayWith is relay with an explicit upstream client (for its timeout).
func (b *proxyBridge) relayWith(method, path string, control bool, client *http.Client) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if b.preflight(w, r) {
			return
		}
		if r.Method != method {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		if control && !b.requireOrigin(w, r) {
			return
		}
		base := b.base()
		if base == "" {
			http.Error(w, "agent not started", http.StatusServiceUnavailable)
			return
		}
		resp, err := b.forward(r, client, base, method, path, io.LimitReader(r.Body, 64<<10), control)
		if err != nil {
			http.Error(w, fmt.Sprintf("agent unreachable: %v", err), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		copyResponse(w, resp)
	}
}

// handleReconnect bounces the tunnel: POST /api/disconnect, then (only if
// that succeeded) POST /api/connect, both with the control header. The
// connect reply ({"ok","error","connected"}) is returned as is; a failed
// disconnect returns its own reply and connect is not attempted.
func (b *proxyBridge) handleReconnect(w http.ResponseWriter, r *http.Request) {
	if b.preflight(w, r) {
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !b.requireOrigin(w, r) {
		return
	}
	base := b.base()
	if base == "" {
		http.Error(w, "agent not started", http.StatusServiceUnavailable)
		return
	}
	for i, path := range []string{"/api/disconnect", "/api/connect"} {
		resp, err := b.forward(r, b.client, base, http.MethodPost, path, nil, true)
		if err != nil {
			http.Error(w, fmt.Sprintf("agent unreachable: %v", err), http.StatusBadGateway)
			return
		}
		if i == 0 && resp.StatusCode/100 == 2 {
			_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
			resp.Body.Close()
			continue
		}
		copyResponse(w, resp)
		resp.Body.Close()
		return
	}
}

// base returns the agent IPC base URL without a trailing slash, or "".
func (b *proxyBridge) base() string {
	if b.agentBase == nil {
		return ""
	}
	return strings.TrimRight(b.agentBase(), "/")
}

// forward sends one fresh request to the agent IPC API. No browser headers
// (Origin, Cookie) are carried over, which the agent's control guard
// requires; the browser's query string is passed through.
func (b *proxyBridge) forward(r *http.Request, client *http.Client, base, method, path string, body io.Reader, control bool) (*http.Response, error) {
	target := base + path
	if r.URL.RawQuery != "" {
		target += "?" + r.URL.RawQuery
	}
	req, err := http.NewRequestWithContext(r.Context(), method, target, body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	if control {
		req.Header.Set(agent.ControlHeader, "1")
	}
	return client.Do(req)
}

// copyResponse relays an upstream JSON reply (status + body, capped).
func copyResponse(w http.ResponseWriter, resp *http.Response) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, io.LimitReader(resp.Body, 4<<20))
}

// handleTelemetry serves the running agent's cached WUSP data model in the
// same shape as fiberagent-tiny's /api/wusp/telemetry.
func (b *proxyBridge) handleTelemetry(w http.ResponseWriter, r *http.Request) {
	if b.preflight(w, r) {
		return
	}
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var msg *wusp.Message
	started := false
	if b.telemetry != nil {
		msg, started = b.telemetry()
	}
	if !started {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"ok": false, "error": "agent not started"})
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if msg == nil || len(msg.Fields) == 0 {
		_ = json.NewEncoder(w).Encode(map[string]any{"fields": []any{}})
		return
	}
	_ = json.NewEncoder(w).Encode(msg)
}

// allowedOrigin is the single browser origin the bridge trusts.
func (b *proxyBridge) allowedOrigin() string {
	if b.corsOrigin == "" {
		return defaultCORSOrigin
	}
	return b.corsOrigin
}

// requireOrigin admits a state-changing request only from the allowed
// origin; anything else (including no Origin) gets 403.
func (b *proxyBridge) requireOrigin(w http.ResponseWriter, r *http.Request) bool {
	if r.Header.Get("Origin") != b.allowedOrigin() {
		writeJSON(w, http.StatusForbidden, map[string]any{"ok": false, "error": "forbidden origin"})
		return false
	}
	return true
}

// preflight sets the CORS headers and answers OPTIONS; it reports whether
// the request was fully handled.
func (b *proxyBridge) preflight(w http.ResponseWriter, r *http.Request) bool {
	b.corsHeaders(w, r)
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return true
	}
	return false
}

// corsHeaders allows only the configured origin (default: the OLT origin).
func (b *proxyBridge) corsHeaders(w http.ResponseWriter, r *http.Request) {
	w.Header().Add("Vary", "Origin")
	if origin := r.Header.Get("Origin"); origin != "" && origin == b.allowedOrigin() {
		w.Header().Set("Access-Control-Allow-Origin", origin)
	}
	w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
	w.Header().Set("Access-Control-Allow-Headers", "Content-Type")
}

// oltShell runs commands on the OLT over its debug telnetd and returns the
// combined output. Credentials come from flags; empty host disables the
// channel.
type oltShell struct {
	host string
	user string
	pass string
}

func (s *oltShell) exec(cmds ...string) (string, error) {
	if s == nil || s.host == "" {
		return "", fmt.Errorf("olt shell not configured")
	}
	conn, err := net.DialTimeout("tcp", s.host, 8*time.Second)
	if err != nil {
		return "", err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(30 * time.Second))
	buf := make([]byte, 4096)
	read := func(wait time.Duration) string {
		var out strings.Builder
		conn.SetReadDeadline(time.Now().Add(wait))
		for {
			n, err := conn.Read(buf)
			if n > 0 {
				out.Write(buf[:n])
			}
			if err != nil {
				break
			}
		}
		return out.String()
	}
	// login handshake: banner -> "login:" -> user -> "Password:" -> pass
	read(1500 * time.Millisecond)
	if _, err := conn.Write([]byte(s.user + "\r\n")); err != nil {
		return "", err
	}
	read(1200 * time.Millisecond)
	if _, err := conn.Write([]byte(s.pass + "\r\n")); err != nil {
		return "", err
	}
	read(1200 * time.Millisecond)
	var out strings.Builder
	for _, cmd := range cmds {
		if _, err := conn.Write([]byte(cmd + "\r\n")); err != nil {
			return out.String(), err
		}
		out.WriteString(read(2500 * time.Millisecond))
	}
	return out.String(), nil
}

// resetOLTClaim regenerates the device claim key on the OLT and republishes
// the onboarding artifacts (same commands as the user.rcS hook).
func (s *oltShell) resetOLTClaim() error {
	script := "rm -f /mnt/config/wantastic/private.key /mnt/config/wantastic/device-claim-key.json; " +
		"head -c 32 /dev/urandom | /tmp/app/wantasticd-olt genkey > /tmp/wan-gen.out; " +
		"grep '^PRIVATE=' /tmp/wan-gen.out | cut -d= -f2- > /mnt/config/wantastic/private.key; " +
		"PRIV=$(cat /mnt/config/wantastic/private.key); " +
		"/tmp/app/wantasticd-olt pubkey \"$PRIV\" > /tmp/wan-pub.out; " +
		"URL=$(grep '^CLAIMURL=' /tmp/wan-pub.out | cut -d= -f2-); " +
		"cat > /tmp/app/web/wantastic-onboard.js <<WANEOF\nwindow.__WANTASTIC__ = { claim_url: \"$URL\" };\nWANEOF\n; " +
		"rm -f /tmp/wan-gen.out /tmp/wan-pub.out"
	_, err := s.exec(script)
	return err
}

// writeJSON writes v as JSON with the given status code.
func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

// marshalOK writes a small JSON envelope.
func marshalOK(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}
