//go:build linux || darwin

package relay

import (
	"bufio"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// fakeAgent answers every request with the method, path and body it saw.
// Paths under /api/agent/slow sleep for the ?ms= query value first.
func fakeAgent(t *testing.T) (addr string, hits *atomic.Int32) {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	hits = new(atomic.Int32)
	go http.Serve(ln, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		b, _ := io.ReadAll(r.Body)
		if strings.HasPrefix(r.URL.Path, "/api/agent/slow") {
			ms, _ := strconv.Atoi(r.URL.Query().Get("ms"))
			time.Sleep(time.Duration(ms) * time.Millisecond)
		}
		w.Header().Set("Access-Control-Allow-Origin", "http://olt.test")
		w.Header().Set("X-Seen-Host", r.Host)
		w.Header().Set("X-Seen-Expect", r.Header.Get("Expect"))
		io.WriteString(w, r.Method+" "+r.URL.RequestURI()+" "+string(b))
	}))
	return ln.Addr().String(), hits
}

func startRelay(t *testing.T, upstream string, after func()) string {
	t.Helper()
	return startRelayCfg(t, Config{Upstream: upstream, Origin: "http://olt.test", Workers: 2,
		ClientTimeout: 2 * time.Second, AfterRequest: after})
}

func startRelayCfg(t *testing.T, cfg Config) string {
	t.Helper()
	r, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	port, err := r.Listen("127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go r.Serve()
	t.Cleanup(r.Stop)
	return "http://127.0.0.1:" + strconv.Itoa(port)
}

func do(t *testing.T, method, url, body string) (*http.Response, string) {
	t.Helper()
	return doT(t, method, url, body, 5*time.Second)
}

func doT(t *testing.T, method, url, body string, timeout time.Duration) (*http.Response, string) {
	t.Helper()
	req, _ := http.NewRequest(method, url, strings.NewReader(body))
	req.Header.Set("Origin", "http://olt.test")
	resp, err := (&http.Client{Timeout: timeout}).Do(req)
	if err != nil {
		t.Fatalf("%s %s: %v", method, url, err)
	}
	b, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	return resp, string(b)
}

func TestRelayForwardsAllowedPaths(t *testing.T) {
	up, hits := fakeAgent(t)
	var after atomic.Int32
	base := startRelay(t, up, func() { after.Add(1) })

	resp, body := do(t, "GET", base+"/status?x=1", "")
	if resp.StatusCode != 200 || body != "GET /status?x=1 " {
		t.Fatalf("status: %d %q", resp.StatusCode, body)
	}
	if got := resp.Header.Get("Access-Control-Allow-Origin"); got != "http://olt.test" {
		t.Fatalf("agent CORS header not passed through: %q", got)
	}
	if got := resp.Header.Get("X-Seen-Host"); got != up {
		t.Fatalf("agent saw Host %q, want %q", got, up)
	}
	resp, body = do(t, "POST", base+"/api/agent/state/toggle", `{"on":true}`)
	if resp.StatusCode != 200 || body != `POST /api/agent/state/toggle {"on":true}` {
		t.Fatalf("post: %d %q", resp.StatusCode, body)
	}
	// More requests than workers: buffers must come back to the pool.
	for i := range 10 {
		if resp, _ := do(t, "GET", base+"/api/wusp/telemetry", ""); resp.StatusCode != 200 {
			t.Fatalf("request %d: %d", i, resp.StatusCode)
		}
	}
	if hits.Load() != 12 {
		t.Fatalf("agent hits = %d, want 12", hits.Load())
	}
	deadline := time.Now().Add(time.Second)
	for after.Load() < 12 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if after.Load() != 12 {
		t.Fatalf("AfterRequest ran %d times, want 12", after.Load())
	}
}

func TestRelayRejectsOtherPaths(t *testing.T) {
	up, hits := fakeAgent(t)
	finished := make(chan struct{}, 8)
	base := startRelay(t, up, func() { finished <- struct{}{} })
	for _, p := range []string{"/", "/statusx", "/api/agentx", "/api/agent/../../etc/passwd", "//api/agent/x", "/goform/x"} {
		resp, _ := do(t, "GET", base+p, "")
		if resp.StatusCode != 404 {
			t.Fatalf("%s: status %d, want 404", p, resp.StatusCode)
		}
		// A complete response can reach the client before its worker has
		// returned to the idle pool. Keep this path test sequential.
		select {
		case <-finished:
		case <-time.After(time.Second):
			t.Fatal("relay worker did not finish rejected request")
		}
	}
	if resp, _ := do(t, "DELETE", base+"/status", ""); resp.StatusCode != 405 {
		t.Fatalf("DELETE: %d, want 405", resp.StatusCode)
	}
	if hits.Load() != 0 {
		t.Fatalf("rejected requests reached the agent %d times", hits.Load())
	}
}

func TestRelayAgentDown(t *testing.T) {
	ln, _ := net.Listen("tcp4", "127.0.0.1:0")
	dead := ln.Addr().String()
	ln.Close()
	base := startRelay(t, dead, nil)
	resp, body := do(t, "GET", base+"/status", "")
	if resp.StatusCode != 502 || !strings.Contains(body, "agent unreachable") {
		t.Fatalf("got %d %q", resp.StatusCode, body)
	}
	if resp.Header.Get("Access-Control-Allow-Origin") != "http://olt.test" {
		t.Fatal("relay error lacks the page origin, the page could not read it")
	}
}

// An agent address that never answers the SYN (TEST-NET-1, RFC 5737) must
// produce a 502 within the configured timeout, not the kernel's retry budget.
func TestRelayDialTimeout(t *testing.T) {
	r, err := New(Config{Upstream: "192.0.2.1:9099", Origin: "http://olt.test", Workers: 1,
		ConnectTimeout: 1500 * time.Millisecond})
	if err != nil {
		t.Fatal(err)
	}
	port, err := r.Listen("127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go r.Serve()
	t.Cleanup(r.Stop)
	start := time.Now()
	resp, body := do(t, "GET", "http://127.0.0.1:"+strconv.Itoa(port)+"/status", "")
	took := time.Since(start)
	if resp.StatusCode != 502 || !strings.Contains(body, "agent unreachable") {
		t.Fatalf("got %d %q", resp.StatusCode, body)
	}
	if took > 3*time.Second {
		t.Fatalf("dial took %s, want about the 1.5s timeout", took)
	}
}

func TestRelayOversizeBody(t *testing.T) {
	up, _ := fakeAgent(t)
	base := startRelay(t, up, nil)
	conn, err := net.Dial("tcp4", strings.TrimPrefix(base, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	io.WriteString(conn, "POST /api/agent/x HTTP/1.1\r\nHost: x\r\nContent-Length: 999999\r\n\r\n")
	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != 413 {
		t.Fatalf("status %d, want 413", resp.StatusCode)
	}
}

// raw sends req verbatim on a fresh connection (body written concurrently, so
// a relay that stops reading cannot block the test) and reads the response.
// Like a browser, it fails if the body upload fails or the connection ends in
// a reset rather than a clean close: either shows as "Failed to fetch".
func raw(t *testing.T, base, req, body string) (*http.Response, string) {
	t.Helper()
	return rawDelay(t, base, req, body, 0)
}

// rawDelay is raw that waits before reading the response, like a busy
// browser: a reset sent meanwhile discards the response it had received.
func rawDelay(t *testing.T, base, req, body string, delay time.Duration) (*http.Response, string) {
	t.Helper()
	conn, err := net.Dial("tcp4", strings.TrimPrefix(base, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.WriteString(conn, req); err != nil {
		t.Fatal(err)
	}
	wrote := make(chan error, 1)
	go func() { _, err := io.WriteString(conn, body); wrote <- err }()
	time.Sleep(delay)
	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		t.Fatalf("%q: %v", req, err)
	}
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("%q: reading reply body: %v", req, err)
	}
	if err := <-wrote; err != nil {
		t.Fatalf("%q: sending the body: %v", req, err)
	}
	if _, err := conn.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("%q: connection ended with %v, want a clean close", req, err)
	}
	return resp, string(b)
}

// The agent's slow endpoints (ping up to 70 s) must not hit a short timeout.
func TestRelaySlowAgent(t *testing.T) {
	t.Parallel()
	up, _ := fakeAgent(t)
	base := startRelayCfg(t, Config{Upstream: up, Origin: "http://olt.test"})
	resp, body := doT(t, "GET", base+"/api/agent/slow?ms=10000", "", 20*time.Second)
	if resp.StatusCode != 200 || body != "GET /api/agent/slow?ms=10000 " {
		t.Fatalf("got %d %q", resp.StatusCode, body)
	}
}

func TestRelayReplyTimeout(t *testing.T) {
	t.Parallel()
	up, _ := fakeAgent(t)
	base := startRelayCfg(t, Config{Upstream: up, Origin: "http://olt.test",
		ReplyTimeout: time.Second})
	start := time.Now()
	resp, body := do(t, "GET", base+"/api/agent/slow?ms=3000", "")
	if resp.StatusCode != 504 || !strings.Contains(body, "agent did not reply") {
		t.Fatalf("got %d %q", resp.StatusCode, body)
	}
	if took := time.Since(start); took > 2500*time.Millisecond {
		t.Fatalf("504 took %s, want about the 1s reply timeout", took)
	}
}

// One slow request per default worker: all are served, side by side.
func TestRelayConcurrentSlow(t *testing.T) {
	t.Parallel()
	up, hits := fakeAgent(t)
	base := startRelayCfg(t, Config{Upstream: up, Origin: "http://olt.test"})
	start := time.Now()
	codes := make(chan int, 6)
	for range 6 {
		go func() {
			req, _ := http.NewRequest("GET", base+"/api/agent/slow?ms=2000", nil)
			resp, err := (&http.Client{Timeout: 10 * time.Second}).Do(req)
			if err != nil {
				codes <- -1
				return
			}
			io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
			codes <- resp.StatusCode
		}()
	}
	for range 6 {
		if c := <-codes; c != 200 {
			t.Fatalf("a concurrent request got %d", c)
		}
	}
	if took := time.Since(start); took > 3500*time.Millisecond {
		t.Fatalf("6 requests took %s: not served concurrently", took)
	}
	if hits.Load() != 6 {
		t.Fatalf("agent hits = %d, want 6", hits.Load())
	}
}

func TestRelayExpectContinue(t *testing.T) {
	up, _ := fakeAgent(t)
	base := startRelay(t, up, nil)
	conn, err := net.Dial("tcp4", strings.TrimPrefix(base, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	io.WriteString(conn, "POST /api/agent/connect HTTP/1.1\r\nHost: x\r\n"+
		"Content-Type: application/json\r\nExpect: 100-continue\r\nContent-Length: 11\r\n\r\n")
	br := bufio.NewReader(conn)
	// The relay must invite the body itself, at once (curl would wait 1 s).
	conn.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	line, err := br.ReadString('\n')
	if err != nil || line != "HTTP/1.1 100 Continue\r\n" {
		t.Fatalf("interim reply %q, %v", line, err)
	}
	if blank, _ := br.ReadString('\n'); blank != "\r\n" {
		t.Fatalf("interim reply not terminated: %q", blank)
	}
	conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	io.WriteString(conn, `{"on":true}`)
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != 200 || string(b) != `POST /api/agent/connect {"on":true}` {
		t.Fatalf("got %d %q", resp.StatusCode, b)
	}
	if got := resp.Header.Get("X-Seen-Expect"); got != "" {
		t.Fatalf("agent saw Expect %q, want it dropped", got)
	}
}

func TestRelayChunkedRejected(t *testing.T) {
	up, hits := fakeAgent(t)
	base := startRelay(t, up, nil)
	resp, body := raw(t, base, "POST /api/agent/x HTTP/1.1\r\nHost: x\r\n"+
		"Transfer-Encoding: chunked\r\n\r\n", "5\r\nhello\r\n0\r\n\r\n")
	if resp.StatusCode != 501 || !strings.Contains(body, "chunked") {
		t.Fatalf("got %d %q", resp.StatusCode, body)
	}
	if hits.Load() != 0 {
		t.Fatal("chunked request reached the agent")
	}
}

func TestRelayRejectsEncodedTraversal(t *testing.T) {
	up, hits := fakeAgent(t)
	base := startRelay(t, up, nil)
	for _, p := range []string{"/api/agent/%2e%2e/x", "/api/agent/%2E%2e/%2e%2E/status",
		"/api/agent/x%2Fy", "/api/agent/x%2fy", "/api/agent/%5c..", "/api/agent/%5Cx",
		"/api/agent/a\\b", "/status\\"} {
		resp, body := raw(t, base, "GET "+p+" HTTP/1.1\r\nHost: x\r\n\r\n", "")
		if resp.StatusCode != 404 || !strings.Contains(body, "not relayed") {
			t.Fatalf("%s: got %d %q, want 404", p, resp.StatusCode, body)
		}
	}
	// Other escapes are fine.
	if resp, _ := raw(t, base, "GET /api/agent/a%20b HTTP/1.1\r\nHost: x\r\n\r\n", ""); resp.StatusCode != 200 {
		t.Fatalf("%%20: got %d, want 200", resp.StatusCode)
	}
	if hits.Load() != 1 {
		t.Fatalf("agent hits = %d, want 1", hits.Load())
	}
}

// An error answered before the body is read must still reach the client as
// a readable response, not a connection reset.
func TestRelayErrorWithUnreadBody(t *testing.T) {
	up, hits := fakeAgent(t)
	base := startRelay(t, up, nil)
	body := strings.Repeat("x", 60000)
	for _, tc := range []struct {
		req  string
		code int
	}{
		{"POST /goform/x HTTP/1.1\r\nHost: x\r\nContent-Length: 60000\r\n\r\n", 404},
		{"PUT /status HTTP/1.1\r\nHost: x\r\nContent-Length: 60000\r\n\r\n", 405},
		{"POST /api/agent/x HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", 501},
	} {
		resp, got := rawDelay(t, base, tc.req, body, 300*time.Millisecond)
		if resp.StatusCode != tc.code || !strings.HasPrefix(got, `{"error":`) {
			t.Fatalf("%q: got %d %q, want %d JSON", tc.req, resp.StatusCode, got, tc.code)
		}
		if resp.Header.Get("Access-Control-Allow-Origin") != "http://olt.test" {
			t.Fatalf("%q: error lacks the page origin", tc.req)
		}
	}
	if hits.Load() != 0 {
		t.Fatal("rejected requests reached the agent")
	}
}

// With every worker busy, the 503 must arrive readable too.
func TestRelayBusyReply(t *testing.T) {
	up, hits := fakeAgent(t)
	base := startRelayCfg(t, Config{Upstream: up, Origin: "http://olt.test", Workers: 1})
	done := make(chan struct{})
	go func() {
		defer close(done)
		req, _ := http.NewRequest("GET", base+"/api/agent/slow?ms=1500", nil)
		if resp, err := (&http.Client{Timeout: 10 * time.Second}).Do(req); err == nil {
			resp.Body.Close()
		}
	}()
	for deadline := time.Now().Add(2 * time.Second); hits.Load() == 0; {
		if time.Now().After(deadline) {
			t.Fatal("slow request never reached the agent")
		}
		time.Sleep(10 * time.Millisecond)
	}
	resp, got := rawDelay(t, base, "POST /api/agent/x HTTP/1.1\r\nHost: x\r\nContent-Length: 30000\r\n\r\n",
		strings.Repeat("y", 30000), 200*time.Millisecond)
	if resp.StatusCode != 503 || !strings.Contains(got, "relay busy") {
		t.Fatalf("got %d %q, want 503", resp.StatusCode, got)
	}
	<-done
}

// A client trickling its request must not hold a worker past RequestTimeout.
func TestRelaySlowloris(t *testing.T) {
	up, _ := fakeAgent(t)
	base := startRelayCfg(t, Config{Upstream: up, Origin: "http://olt.test",
		RequestTimeout: time.Second, ClientTimeout: 800 * time.Millisecond})
	conn, err := net.Dial("tcp4", strings.TrimPrefix(base, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	start := time.Now()
	stop := make(chan struct{})
	defer close(stop)
	go func() { // one byte every 200 ms: each read is well inside ClientTimeout
		for _, c := range []byte("GET /status HTTP/1.1\r\nHost: x\r\nX-Pad: aaaaaaaaaaaaaaaaaaaaaaaa") {
			select {
			case <-stop:
				return
			case <-time.After(200 * time.Millisecond):
			}
			if _, err := conn.Write([]byte{c}); err != nil {
				return
			}
		}
	}()
	conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != 408 {
		t.Fatalf("status %d, want 408", resp.StatusCode)
	}
	if took := time.Since(start); took > 2*time.Second {
		t.Fatalf("trickling client held the worker %s, want about 1s", took)
	}
}
