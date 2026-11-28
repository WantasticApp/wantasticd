package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"wantastic-agent/internal/wusp"
)

const testOrigin = "http://192.168.100.100"

type seenRequest struct {
	method, path, query, control, origin string
}

// fakeAgent records what the bridge relays to the IPC API.
func fakeAgent(t *testing.T) (*httptest.Server, *atomic.Pointer[seenRequest]) {
	t.Helper()
	seen := &atomic.Pointer[seenRequest]{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen.Store(&seenRequest{
			method:  r.Method,
			path:    r.URL.Path,
			query:   r.URL.RawQuery,
			control: r.Header.Get("X-Wantastic-Control"),
			origin:  r.Header.Get("Origin"),
		})
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	t.Cleanup(srv.Close)
	return srv, seen
}

func testMux(base string, telemetry func() (*wusp.Message, bool)) *http.ServeMux {
	state := &atomic.Pointer[onboardingState]{}
	state.Store(&onboardingState{})
	return onboardingMux(state, testOrigin, nil, func() string { return base }, telemetry)
}

func do(mux http.Handler, method, target, origin string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, target, nil)
	if origin != "" {
		req.Header.Set("Origin", origin)
	}
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)
	return rec
}

func TestControlRoutesRelayWithHeaderAndQuery(t *testing.T) {
	srv, seen := fakeAgent(t)
	mux := testMux(srv.URL, nil)
	cases := []struct{ route, upstream, query string }{
		{"/api/agent/state/toggle", "/api/state/toggle", ""},
		{"/api/agent/connect", "/api/connect", ""},
		{"/api/agent/disconnect", "/api/disconnect", ""},
		{"/api/agent/exitnode/toggle", "/api/exitnode/toggle", ""},
		{"/api/agent/exitnode/offer", "/api/exitnode/offer", "enabled=on"},
		{"/api/agent/localaccess", "/api/localaccess", "enabled=off"},
	}
	for _, c := range cases {
		seen.Store(nil)
		target := c.route
		if c.query != "" {
			target += "?" + c.query
		}
		rec := do(mux, http.MethodPost, target, testOrigin)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s: code %d body %s", c.route, rec.Code, rec.Body)
		}
		if got := rec.Header().Get("Access-Control-Allow-Origin"); got != testOrigin {
			t.Errorf("%s: ACAO %q", c.route, got)
		}
		s := seen.Load()
		if s == nil {
			t.Fatalf("%s: upstream not called", c.route)
		}
		if s.method != http.MethodPost || s.path != c.upstream || s.query != c.query {
			t.Errorf("%s: upstream saw %s %s?%s", c.route, s.method, s.path, s.query)
		}
		if s.control != "1" {
			t.Errorf("%s: control header %q", c.route, s.control)
		}
		if s.origin != "" {
			t.Errorf("%s: origin leaked upstream: %q", c.route, s.origin)
		}
	}
}

func TestControlRoutesRejectBadOrigin(t *testing.T) {
	srv, seen := fakeAgent(t)
	mux := testMux(srv.URL, nil)
	routes := []string{
		"/api/agent/state/toggle", "/api/agent/connect", "/api/agent/disconnect",
		"/api/agent/exitnode/toggle", "/api/agent/exitnode/offer?enabled=on",
		"/api/agent/localaccess?enabled=on", "/api/olt/reset", "/api/agent/reconnect",
	}
	for _, route := range routes {
		for _, origin := range []string{"", "https://evil.example", testOrigin + ".evil.example", testOrigin + "/"} {
			seen.Store(nil)
			rec := do(mux, http.MethodPost, route, origin)
			if rec.Code != http.StatusForbidden {
				t.Fatalf("%s origin %q: code %d", route, origin, rec.Code)
			}
			var body struct {
				OK    bool   `json:"ok"`
				Error string `json:"error"`
			}
			if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil || body.OK || body.Error != "forbidden origin" {
				t.Errorf("%s origin %q: body %s", route, origin, rec.Body)
			}
			if seen.Load() != nil {
				t.Errorf("%s origin %q: upstream was called", route, origin)
			}
		}
	}
}

func TestReadOnlyRoutesCORS(t *testing.T) {
	srv, seen := fakeAgent(t)
	mux := testMux(srv.URL, func() (*wusp.Message, bool) { return nil, true })
	for _, route := range []string{"/status", "/qr.png", "/api/wusp/telemetry", "/api/agent/status", "/api/agent/connect", "/api/olt/reset", "/api/agent/reconnect", "/api/agent/ping"} {
		rec := do(mux, http.MethodOptions, route, testOrigin)
		if rec.Code != http.StatusNoContent {
			t.Errorf("OPTIONS %s: code %d", route, rec.Code)
		}
		if rec.Header().Get("Access-Control-Allow-Origin") != testOrigin || !strings.Contains(strings.Join(rec.Header().Values("Vary"), ","), "Origin") {
			t.Errorf("OPTIONS %s: headers %v", route, rec.Header())
		}
	}
	rec := do(mux, http.MethodGet, "/status", testOrigin)
	if rec.Code != http.StatusOK || rec.Header().Get("Access-Control-Allow-Origin") != testOrigin {
		t.Errorf("/status: code %d headers %v", rec.Code, rec.Header())
	}
	if rec := do(mux, http.MethodGet, "/status", "https://evil.example"); rec.Header().Get("Access-Control-Allow-Origin") != "" {
		t.Errorf("/status: ACAO granted to foreign origin")
	}
	// Read-only relay is not origin-gated and carries no control header.
	rec = do(mux, http.MethodGet, "/api/agent/status", "")
	if rec.Code != http.StatusOK {
		t.Fatalf("/api/agent/status: code %d", rec.Code)
	}
	if s := seen.Load(); s == nil || s.path != "/api/status" || s.control != "" {
		t.Errorf("/api/agent/status: upstream saw %+v", s)
	}
}

func TestTelemetry(t *testing.T) {
	mux := testMux("", func() (*wusp.Message, bool) { return nil, false })
	if rec := do(mux, http.MethodGet, "/api/wusp/telemetry", testOrigin); rec.Code != http.StatusServiceUnavailable {
		t.Errorf("not started: code %d", rec.Code)
	}
	mux = testMux("", func() (*wusp.Message, bool) { return &wusp.Message{}, true })
	rec := do(mux, http.MethodGet, "/api/wusp/telemetry", testOrigin)
	if rec.Code != http.StatusOK || strings.TrimSpace(rec.Body.String()) != `{"fields":[]}` {
		t.Errorf("empty: code %d body %s", rec.Code, rec.Body)
	}
	msg := wusp.NewMessage()
	msg.SetString("Device.DeviceInfo.SoftwareVersion", "1.2.3")
	mux = testMux("", func() (*wusp.Message, bool) { return msg, true })
	rec = do(mux, http.MethodGet, "/api/wusp/telemetry", testOrigin)
	want, _ := json.Marshal(msg)
	if rec.Code != http.StatusOK || strings.TrimSpace(rec.Body.String()) != string(want) {
		t.Errorf("fields: code %d body %s want %s", rec.Code, rec.Body, want)
	}
	if rec.Header().Get("Access-Control-Allow-Origin") != testOrigin {
		t.Errorf("telemetry: missing ACAO")
	}
}

func TestAgentNotStarted(t *testing.T) {
	mux := testMux("", nil)
	if rec := do(mux, http.MethodPost, "/api/agent/connect", testOrigin); rec.Code != http.StatusServiceUnavailable {
		t.Errorf("connect before start: code %d", rec.Code)
	}
	if rec := do(mux, http.MethodPost, "/api/agent/reconnect", testOrigin); rec.Code != http.StatusServiceUnavailable {
		t.Errorf("reconnect before start: code %d", rec.Code)
	}
	if rec := do(mux, http.MethodGet, "/api/agent/ping", testOrigin); rec.Code != http.StatusServiceUnavailable {
		t.Errorf("ping before start: code %d", rec.Code)
	}
}

// seqAgent records every relayed request in order; status maps a path to
// the code it answers with (default 200).
func seqAgent(t *testing.T, status map[string]int) (*httptest.Server, func() []seenRequest) {
	t.Helper()
	var mu sync.Mutex
	var log []seenRequest
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		log = append(log, seenRequest{
			method: r.Method, path: r.URL.Path, query: r.URL.RawQuery,
			control: r.Header.Get("X-Wantastic-Control"), origin: r.Header.Get("Origin"),
		})
		mu.Unlock()
		code := http.StatusOK
		if c, ok := status[r.URL.Path]; ok {
			code = c
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		_, _ = w.Write([]byte(`{"ok":true,"connected":true,"path":"` + r.URL.Path + `"}`))
	}))
	t.Cleanup(srv.Close)
	return srv, func() []seenRequest {
		mu.Lock()
		defer mu.Unlock()
		return append([]seenRequest(nil), log...)
	}
}

func TestReconnectDisconnectsThenConnects(t *testing.T) {
	srv, calls := seqAgent(t, nil)
	mux := testMux(srv.URL, nil)
	rec := do(mux, http.MethodPost, "/api/agent/reconnect", testOrigin)
	if rec.Code != http.StatusOK {
		t.Fatalf("code %d body %s", rec.Code, rec.Body)
	}
	if rec.Header().Get("Access-Control-Allow-Origin") != testOrigin {
		t.Errorf("missing ACAO")
	}
	if !strings.Contains(rec.Body.String(), `"path":"/api/connect"`) {
		t.Errorf("expected connect reply, got %s", rec.Body)
	}
	got := calls()
	if len(got) != 2 || got[0].path != "/api/disconnect" || got[1].path != "/api/connect" {
		t.Fatalf("upstream calls %+v", got)
	}
	for _, c := range got {
		if c.method != http.MethodPost || c.control != "1" || c.origin != "" {
			t.Errorf("upstream %s: method %s control %q origin %q", c.path, c.method, c.control, c.origin)
		}
	}
	if rec := do(mux, http.MethodGet, "/api/agent/reconnect", testOrigin); rec.Code != http.StatusMethodNotAllowed {
		t.Errorf("GET reconnect: code %d", rec.Code)
	}
}

func TestReconnectStopsWhenDisconnectFails(t *testing.T) {
	srv, calls := seqAgent(t, map[string]int{"/api/disconnect": http.StatusConflict})
	mux := testMux(srv.URL, nil)
	rec := do(mux, http.MethodPost, "/api/agent/reconnect", testOrigin)
	if rec.Code != http.StatusConflict || !strings.Contains(rec.Body.String(), `"path":"/api/disconnect"`) {
		t.Fatalf("code %d body %s", rec.Code, rec.Body)
	}
	if got := calls(); len(got) != 1 || got[0].path != "/api/disconnect" {
		t.Errorf("connect must not run after a failed disconnect: %+v", got)
	}
}

func TestPingReadOnlyRelay(t *testing.T) {
	srv, seen := fakeAgent(t)
	mux := testMux(srv.URL, nil)
	q := "target=10.6.81.33&count=4&interval=250&timeout=1000"
	// Not origin-gated: no Origin and a foreign Origin both relay, but
	// only the allowed origin gets ACAO.
	for _, origin := range []string{"", "https://evil.example", testOrigin} {
		seen.Store(nil)
		rec := do(mux, http.MethodGet, "/api/agent/ping?"+q, origin)
		if rec.Code != http.StatusOK {
			t.Fatalf("origin %q: code %d", origin, rec.Code)
		}
		wantACAO := ""
		if origin == testOrigin {
			wantACAO = testOrigin
		}
		if got := rec.Header().Get("Access-Control-Allow-Origin"); got != wantACAO {
			t.Errorf("origin %q: ACAO %q", origin, got)
		}
		s := seen.Load()
		if s == nil || s.method != http.MethodGet || s.path != "/api/ping" || s.query != q || s.control != "" || s.origin != "" {
			t.Errorf("origin %q: upstream saw %+v", origin, s)
		}
	}
	seen.Store(nil)
	if rec := do(mux, http.MethodPost, "/api/agent/ping", testOrigin); rec.Code != http.StatusMethodNotAllowed || seen.Load() != nil {
		t.Errorf("POST ping: code %d", rec.Code)
	}
}

func TestPingUsesLongTimeout(t *testing.T) {
	b := newProxyBridge(nil, nil, "")
	if b.slowClient.Timeout < 65*time.Second {
		t.Errorf("ping relay timeout %v shorter than the agent's 60 s + 5 s cap", b.slowClient.Timeout)
	}
}
