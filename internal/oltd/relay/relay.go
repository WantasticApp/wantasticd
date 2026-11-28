//go:build linux || darwin

// Package relay forwards the OLT web UI's Wantastic Cloud page calls to the
// device agent, so the browser only ever talks to the OLT.
//
// It follows the helper's runtime rules (no epoll on the OLT kernel, GC off):
// raw blocking sockets, poll(2) for accept and for every read deadline, no net
// package, no timers (deadlines are time.Now comparisons), and a fixed set of
// workers, each with its own preallocated buffer, so a request allocates
// almost nothing.
package relay

import (
	"bytes"
	"fmt"
	"net/netip"
	"strconv"
	"sync/atomic"
	"time"

	"golang.org/x/sys/unix"
)

// Config configures a Relay. Zero values take the defaults noted.
type Config struct {
	// Upstream is the agent address, IPv4 "ip:port".
	Upstream string
	// Origin is the web UI origin (e.g. "http://192.168.100.100"). Relay
	// errors carry it as Access-Control-Allow-Origin so the page can show them;
	// successful replies pass the agent's own CORS headers through.
	Origin string
	// Prefixes are the only request paths forwarded; anything else is 404.
	Prefixes []string
	// Workers caps concurrent requests; each worker owns one buffer
	// (default 6: one agent ping can hold a worker for about 70 s).
	Workers int
	// ClientTimeout bounds each read/write on the browser socket (default 8 s).
	ClientTimeout time.Duration
	// RequestTimeout bounds reading the whole request head and body, so a
	// client trickling bytes cannot hold a worker (default 10 s).
	RequestTimeout time.Duration
	// ConnectTimeout bounds the agent connect and the request write to it
	// (default 8 s).
	ConnectTimeout time.Duration
	// ReplyTimeout bounds the agent's reply: /api/agent/ping alone can take
	// 70 s (default 75 s).
	ReplyTimeout time.Duration
	// MaxReply caps the upstream reply passed back to the browser.
	MaxReply int
	// AfterRequest runs after every request (the helper checks its heap here).
	AfterRequest func()
	Logf         func(format string, args ...any)
}

const (
	maxHeader = 8 << 10
	maxBody   = 64 << 10
	bufSize   = maxHeader + maxBody
	// headSlack is kept free after the request head so the outgoing head
	// (same lines minus hop-by-hop ones, plus Host and Connection) can be
	// rebuilt in place.
	headSlack = 64

	lingerBytes  = 64 << 10    // most a rejected request is drained for
	lingerTime   = time.Second // longest a worker drains a rejected request
	busyLinger   = 300 * time.Millisecond
	busyBufSize  = 4 << 10 // drain buffer of the 503 drainer
	busyBacklog  = 4       // 503'd sockets waiting to be drained
	pollInterval = 500     // ms, accept loop Stop latency
)

var (
	crlf        = []byte("\r\n")
	crlfcrlf    = []byte("\r\n\r\n")
	http11      = []byte("HTTP/1.1")
	continue100 = []byte("HTTP/1.1 100 Continue\r\n\r\n")
)

// DefaultPrefixes are the agent paths the Wantastic Cloud page uses.
var DefaultPrefixes = []string{"/status", "/api/agent/", "/api/wusp/"}

// Relay is an HTTP/1.x forwarder with a path allowlist.
type Relay struct {
	cfg      Config
	up       unix.SockaddrInet4
	upStr    string
	hostTail []byte // "Host: <upstream>\r\nConnection: close\r\n\r\n"
	busy     []byte // the complete 503 reply
	lfd      int
	workers  []worker
	busyBuf  []byte
	clientTV unix.Timeval
	connTV   unix.Timeval
	replyTV  unix.Timeval
	stop     atomic.Bool
}

// New validates cfg and returns a Relay.
func New(cfg Config) (*Relay, error) {
	ap, err := netip.ParseAddrPort(cfg.Upstream)
	if err != nil || !ap.Addr().Is4() {
		return nil, fmt.Errorf("relay: upstream: want IPv4 ip:port, got %q", cfg.Upstream)
	}
	if cfg.Workers <= 0 {
		cfg.Workers = 6
	}
	if cfg.ClientTimeout <= 0 {
		cfg.ClientTimeout = 8 * time.Second
	}
	if cfg.RequestTimeout <= 0 {
		cfg.RequestTimeout = 10 * time.Second
	}
	if cfg.ConnectTimeout <= 0 {
		cfg.ConnectTimeout = 8 * time.Second
	}
	if cfg.ReplyTimeout <= 0 {
		cfg.ReplyTimeout = 75 * time.Second
	}
	if cfg.MaxReply <= 0 {
		cfg.MaxReply = 1 << 20
	}
	if len(cfg.Prefixes) == 0 {
		cfg.Prefixes = DefaultPrefixes
	}
	if cfg.Logf == nil {
		cfg.Logf = func(string, ...any) {}
	}
	r := &Relay{cfg: cfg, lfd: -1}
	r.up = unix.SockaddrInet4{Port: int(ap.Port()), Addr: ap.Addr().As4()}
	r.upStr = ap.String()
	r.hostTail = []byte("Host: " + r.upStr + "\r\nConnection: close\r\n\r\n")
	if len(r.hostTail) > headSlack {
		return nil, fmt.Errorf("relay: upstream %q too long", cfg.Upstream)
	}
	r.busy = r.errorReply(make([]byte, 0, 512), 503, "relay busy")
	r.clientTV = unix.NsecToTimeval(cfg.ClientTimeout.Nanoseconds())
	r.connTV = unix.NsecToTimeval(cfg.ConnectTimeout.Nanoseconds())
	r.replyTV = unix.NsecToTimeval(cfg.ReplyTimeout.Nanoseconds())
	r.workers = make([]worker, cfg.Workers)
	for i := range r.workers {
		r.workers[i] = worker{buf: make([]byte, bufSize), up: new(unix.SockaddrInet4)}
	}
	r.busyBuf = make([]byte, busyBufSize)
	return r, nil
}

// Listen binds the relay's TCP listener ("ip:port", IPv4).
func (r *Relay) Listen(addr string) (port int, err error) {
	ap, err := netip.ParseAddrPort(addr)
	if err != nil || !ap.Addr().Is4() {
		return 0, fmt.Errorf("relay: listen: want IPv4 ip:port, got %q", addr)
	}
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_STREAM, 0)
	if err != nil {
		return 0, fmt.Errorf("relay: socket: %w", err)
	}
	unix.CloseOnExec(fd)
	_ = unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_REUSEADDR, 1)
	if err := unix.Bind(fd, &unix.SockaddrInet4{Port: int(ap.Port()), Addr: ap.Addr().As4()}); err != nil {
		unix.Close(fd)
		return 0, fmt.Errorf("relay: bind %s: %w", addr, err)
	}
	if err := unix.Listen(fd, 8); err != nil {
		unix.Close(fd)
		return 0, fmt.Errorf("relay: listen: %w", err)
	}
	// Non-blocking, so an accept after poll cannot hang when the client
	// vanished in between (accept then returns EAGAIN).
	if err := unix.SetNonblock(fd, true); err != nil {
		unix.Close(fd)
		return 0, fmt.Errorf("relay: listen: %w", err)
	}
	if sa, err := unix.Getsockname(fd); err == nil {
		if in4, ok := sa.(*unix.SockaddrInet4); ok {
			port = in4.Port
		}
	}
	r.lfd = fd
	return port, nil
}

// Serve runs the accept loop until Stop. Connections beyond Workers get 503.
func (r *Relay) Serve() error {
	// idle holds the workers free for a connection; a worker puts itself
	// back once its connection is closed.
	idle := make(chan *worker, len(r.workers))
	busy := make(chan int, busyBacklog)
	defer func() {
		for i := range r.workers {
			close(r.workers[i].conns)
		}
		close(busy)
		unix.Close(r.lfd)
	}()
	for i := range r.workers {
		w := &r.workers[i]
		w.conns = make(chan int, 1)
		idle <- w
		go r.work(w, idle)
	}
	go r.drainBusy(busy)

	pfd := [1]unix.PollFd{{Fd: int32(r.lfd), Events: unix.POLLIN}}
	for !r.stop.Load() {
		pfd[0].Revents = 0
		if _, err := unix.Poll(pfd[:], pollInterval); err != nil {
			if err == unix.EINTR {
				continue
			}
			return fmt.Errorf("relay: poll: %w", err)
		}
		if pfd[0].Revents&unix.POLLIN == 0 {
			continue
		}
		cfd, _, err := unix.Accept(r.lfd)
		if err != nil {
			if err == unix.EINTR || err == unix.EAGAIN || err == unix.ECONNABORTED {
				continue
			}
			return fmt.Errorf("relay: accept: %w", err)
		}
		unix.CloseOnExec(cfd)
		// BSDs hand out accepted sockets with the listener's O_NONBLOCK;
		// client I/O is blocking, bounded by SO_RCVTIMEO/SO_SNDTIMEO.
		_ = unix.SetNonblock(cfd, false)
		_ = unix.SetsockoptTimeval(cfd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &r.clientTV)
		_ = unix.SetsockoptTimeval(cfd, unix.SOL_SOCKET, unix.SO_SNDTIMEO, &r.clientTV)
		select {
		case w := <-idle:
			w.conns <- cfd // never blocks: one slot, and w is idle
		default:
			// A fresh socket's send buffer is empty: this write does not block.
			writeAll(cfd, r.busy)
			select {
			case busy <- cfd:
			default:
				unix.Close(cfd)
			}
		}
	}
	return nil
}

// Stop ends Serve within one poll interval.
func (r *Relay) Stop() { r.stop.Store(true) }

// worker is one request slot's preallocated state.
type worker struct {
	buf   []byte              // request head, body, then reply scratch
	up    *unix.SockaddrInet4 // agent address for connect (it caches its raw form)
	conns chan int            // the connection handed to this worker
}

func (r *Relay) work(w *worker, idle chan<- *worker) {
	for cfd := range w.conns {
		r.handle(cfd, w)
		unix.Close(cfd)
		idle <- w
		if r.cfg.AfterRequest != nil {
			r.cfg.AfterRequest()
		}
	}
}

// drainBusy lingers on 503'd sockets one at a time, briefly, so their unread
// request bytes do not turn the close into a reset that hides the 503.
func (r *Relay) drainBusy(busy <-chan int) {
	for fd := range busy {
		linger(fd, r.busyBuf, lingerBytes, busyLinger)
		unix.Close(fd)
	}
}

// reqHead is what handle needs from the request head.
type reqHead struct {
	method, target  []byte
	protoAt, hdrsAt int // offsets of the protocol and the first header line
	clen            int
	chunked, expect bool
}

func (r *Relay) handle(cfd int, w *worker) {
	buf := w.buf
	// Read the request head (and any body bytes that came with it) under one
	// deadline for the whole request.
	deadline := time.Now().Add(r.cfg.RequestTimeout)
	limit := maxHeader - headSlack
	n, end := 0, -1
	for end < 0 {
		if n == limit {
			r.reject(cfd, buf, 431, "request header too large")
			return
		}
		if !r.readable(cfd, buf, deadline) {
			return
		}
		m, err := unix.Read(cfd, buf[n:limit])
		if err == unix.EINTR || err == unix.EAGAIN {
			continue
		}
		if err != nil || m <= 0 {
			return
		}
		from := max(n-3, 0)
		n += m
		if i := bytes.Index(buf[from:n], crlfcrlf); i >= 0 {
			end = from + i
		}
	}

	var h reqHead
	if code, msg := parseHead(buf[:end], &h); code != 0 {
		r.reject(cfd, buf, code, msg)
		return
	}
	if !r.allowed(h.target) {
		r.reject(cfd, buf, 404, "not relayed")
		return
	}

	// Body: move the bytes already read after the head to the body area,
	// then read the rest (announcing 100 Continue if the client waits for it).
	body := buf[maxHeader : maxHeader+h.clen]
	got := copy(body, buf[end+4:n])
	if h.expect && got < h.clen && !writeAll(cfd, continue100) {
		return
	}
	for got < h.clen {
		if !r.readable(cfd, buf[:maxHeader], deadline) {
			return
		}
		m, err := unix.Read(cfd, body[got:])
		if err == unix.EINTR || err == unix.EAGAIN {
			continue
		}
		if err != nil || m <= 0 {
			return
		}
		got += m
	}

	out := r.rewriteHead(buf, end, &h)

	ufd, err := r.dial(w.up)
	if err != nil {
		r.cfg.Logf("relay: agent %s unreachable: %v", r.upStr, err)
		r.reject(cfd, buf, 502, "agent unreachable")
		return
	}
	defer unix.Close(ufd)
	if !writeAll(ufd, out) || !writeAll(ufd, body) {
		r.reject(cfd, buf, 502, "agent write failed")
		return
	}

	// Stream the reply back as it arrives, reusing the header area as scratch.
	replyBy := time.Now().Add(r.cfg.ReplyTimeout)
	scratch := buf[:maxHeader]
	total := 0
	for {
		err := waitIn(ufd, replyBy)
		m := 0
		if err == nil {
			m, err = unix.Read(ufd, scratch)
			if err == unix.EINTR || err == unix.EAGAIN {
				continue
			}
		}
		if m <= 0 || err != nil {
			if total == 0 {
				if err == unix.ETIMEDOUT {
					r.cfg.Logf("relay: agent gave no reply within %s", r.cfg.ReplyTimeout)
				}
				r.reject(cfd, buf, 504, "agent did not reply")
			}
			return
		}
		total += m
		if total > r.cfg.MaxReply || !writeAll(cfd, scratch[:m]) {
			return
		}
	}
}

// parseHead validates the request head and fills h. A non-zero code is the
// error status to answer with.
func parseHead(head []byte, h *reqHead) (code int, msg string) {
	// Without header lines, the request line's CRLF is the first half of
	// the CRLFCRLF just past head.
	line, rest := head, []byte(nil)
	h.hdrsAt = len(head) + 2
	if i := bytes.Index(head, crlf); i >= 0 {
		line, rest, h.hdrsAt = head[:i], head[i+2:], i+2
	}
	// METHOD SP target SP HTTP/1.x, single spaces.
	sp1 := bytes.IndexByte(line, ' ')
	sp2 := bytes.LastIndexByte(line, ' ')
	if sp1 <= 0 || sp2 <= sp1+1 || bytes.IndexByte(line[sp1+1:sp2], ' ') >= 0 {
		return 400, "bad request line"
	}
	proto := line[sp2+1:]
	if len(proto) != len(http11) || !bytes.HasPrefix(proto, http11[:7]) {
		return 400, "bad request line"
	}
	h.method, h.target, h.protoAt = line[:sp1], line[sp1+1:sp2], sp2+1
	if m := string(h.method); m != "GET" && m != "POST" && m != "OPTIONS" {
		return 405, "method not allowed"
	}

	clenSeen := false
	for len(rest) > 0 {
		l := rest
		if i := bytes.Index(rest, crlf); i >= 0 {
			l, rest = rest[:i], rest[i+2:]
		} else {
			rest = nil
		}
		if l[0] == ' ' || l[0] == '\t' {
			return 400, "folded header"
		}
		c := bytes.IndexByte(l, ':')
		if c < 0 {
			continue
		}
		k, v := bytes.TrimSpace(l[:c]), bytes.TrimSpace(l[c+1:])
		switch {
		case foldEq(k, "transfer-encoding"):
			h.chunked = true
		case foldEq(k, "expect"):
			h.expect = foldEq(v, "100-continue")
		case foldEq(k, "content-length"):
			c, ok := atoi(v)
			if !ok || (clenSeen && c != h.clen) {
				return 400, "bad content-length"
			}
			if c > maxBody {
				return 413, "body too large"
			}
			h.clen, clenSeen = c, true
		}
	}
	if h.chunked {
		return 501, "chunked request bodies are not supported"
	}
	return 0, ""
}

// rewriteHead turns the request head in buf[:end] into the agent's request
// head, in place: HTTP/1.1, hop-by-hop headers and Expect dropped, Host set to
// the agent, Connection: close. Lines only ever move left, so the copies never
// overwrite a line not yet read. The body must already be out of buf[:end+4].
func (r *Relay) rewriteHead(buf []byte, end int, h *reqHead) []byte {
	copy(buf[h.protoAt:], http11)
	w := h.hdrsAt
	var rest []byte
	if h.hdrsAt < end {
		rest = buf[h.hdrsAt:end]
	}
	for len(rest) > 0 {
		l := rest
		if i := bytes.Index(rest, crlf); i >= 0 {
			l, rest = rest[:i], rest[i+2:]
		} else {
			rest = nil
		}
		if dropHeader(l) {
			continue
		}
		w += copy(buf[w:], l)
		w += copy(buf[w:], crlf)
	}
	w += copy(buf[w:], r.hostTail)
	return buf[:w]
}

func dropHeader(l []byte) bool {
	c := bytes.IndexByte(l, ':')
	if c < 0 {
		return true
	}
	k := bytes.TrimSpace(l[:c])
	for _, d := range [...]string{"host", "connection", "keep-alive", "proxy-connection",
		"transfer-encoding", "te", "upgrade", "expect"} {
		if foldEq(k, d) {
			return true
		}
	}
	return false
}

func (r *Relay) allowed(target []byte) bool {
	path := target
	if i := bytes.IndexByte(target, '?'); i >= 0 {
		path = target[:i]
	}
	if len(path) == 0 || path[0] != '/' || bytes.Contains(path, []byte("..")) ||
		bytes.Contains(path, []byte("//")) || bytes.IndexByte(path, '\\') >= 0 {
		return false
	}
	// Encoded '.', '/' and '\' (%2e, %2f, %5c in any case) could become a
	// traversal once the agent decodes the path.
	for i := bytes.IndexByte(path, '%'); i >= 0; {
		if i+2 < len(path) {
			c1, c2 := path[i+1], path[i+2]|0x20
			if (c1 == '2' && (c2 == 'e' || c2 == 'f')) || (c1 == '5' && c2 == 'c') {
				return false
			}
		}
		j := bytes.IndexByte(path[i+1:], '%')
		if j < 0 {
			break
		}
		i += 1 + j
	}
	for _, p := range r.cfg.Prefixes {
		if len(p) > 0 && p[len(p)-1] == '/' {
			if len(path) >= len(p) && string(path[:len(p)]) == p {
				return true
			}
		} else if string(path) == p {
			return true
		}
	}
	return false
}

func (r *Relay) dial(up *unix.SockaddrInet4) (int, error) {
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_STREAM, 0)
	if err != nil {
		return -1, err
	}
	unix.CloseOnExec(fd)
	// Non-blocking connect bounded by poll(2): old kernels do not all honour
	// SO_SNDTIMEO on connect, and a dead agent must not hold a worker for
	// the kernel's SYN retry budget. The socket goes back to blocking I/O
	// once connected: writes bounded by SO_SNDTIMEO, reads by poll(2) with
	// SO_RCVTIMEO as a backstop.
	if err := unix.SetNonblock(fd, true); err != nil {
		unix.Close(fd)
		return -1, err
	}
	*up = r.up
	err = unix.Connect(fd, up)
	if err == unix.EINPROGRESS || err == unix.EINTR {
		err = waitConnected(fd, time.Now().Add(r.cfg.ConnectTimeout))
	}
	if err == nil {
		err = unix.SetNonblock(fd, false)
	}
	if err != nil {
		unix.Close(fd)
		return -1, err
	}
	_ = unix.SetsockoptTimeval(fd, unix.SOL_SOCKET, unix.SO_SNDTIMEO, &r.connTV)
	_ = unix.SetsockoptTimeval(fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &r.replyTV)
	return fd, nil
}

func waitConnected(fd int, deadline time.Time) error {
	if err := waitFor(fd, unix.POLLOUT, deadline); err != nil {
		return err
	}
	soErr, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_ERROR)
	if err != nil {
		return err
	}
	if soErr != 0 {
		return unix.Errno(soErr)
	}
	return nil
}

// waitIn waits until fd is readable (data, EOF or error) or the deadline
// passes (ETIMEDOUT).
func waitIn(fd int, deadline time.Time) error { return waitFor(fd, unix.POLLIN, deadline) }

func waitFor(fd int, events int16, deadline time.Time) error {
	pfd := [1]unix.PollFd{{Fd: int32(fd), Events: events}}
	for {
		left := time.Until(deadline)
		if left <= 0 {
			return unix.ETIMEDOUT
		}
		ms := int((left + time.Millisecond - 1) / time.Millisecond)
		pfd[0].Revents = 0
		n, err := unix.Poll(pfd[:], ms)
		if err == unix.EINTR || (err == nil && n == 0) {
			continue // the deadline check above ends it
		}
		return err
	}
}

// readable waits for request bytes from the client until deadline; on
// timeout it answers 408. False means stop handling the request.
func (r *Relay) readable(cfd int, scratch []byte, deadline time.Time) bool {
	err := waitIn(cfd, deadline)
	if err == unix.ETIMEDOUT {
		r.reject(cfd, scratch, 408, "request timeout")
	}
	return err == nil
}

// reject answers with a JSON error, then lingers so request bytes still in
// flight do not turn the close into a reset (browsers would show "Failed to
// fetch" instead of the error). scratch is overwritten.
func (r *Relay) reject(fd int, scratch []byte, code int, msg string) {
	if writeAll(fd, r.errorReply(scratch[:0], code, msg)) {
		linger(fd, scratch, lingerBytes, lingerTime)
	}
}

// linger half-closes fd and discards what the client still sends, up to max
// bytes or until the client closes or d passes.
func linger(fd int, scratch []byte, max int, d time.Duration) {
	if unix.Shutdown(fd, unix.SHUT_WR) != nil {
		return
	}
	deadline := time.Now().Add(d)
	for max > 0 {
		if waitIn(fd, deadline) != nil {
			return
		}
		p := scratch
		if len(p) > max {
			p = p[:max]
		}
		m, err := unix.Read(fd, p)
		if err == unix.EINTR || err == unix.EAGAIN {
			continue
		}
		if err != nil || m <= 0 {
			return
		}
		max -= m
	}
}

// errorReply appends a small JSON error reply the page can display to b.
// msg must not need JSON escaping (all callers pass constants).
func (r *Relay) errorReply(b []byte, code int, msg string) []byte {
	b = append(b, "HTTP/1.1 "...)
	b = strconv.AppendInt(b, int64(code), 10)
	b = append(b, ' ')
	b = append(b, statusText(code)...)
	b = append(b, "\r\nContent-Type: application/json\r\nContent-Length: "...)
	b = strconv.AppendInt(b, int64(len(`{"error":""}`)+len(msg)), 10)
	b = append(b, "\r\nCache-Control: no-store\r\nConnection: close\r\n"...)
	if r.cfg.Origin != "" {
		b = append(b, "Access-Control-Allow-Origin: "...)
		b = append(b, r.cfg.Origin...)
		b = append(b, "\r\n"...)
	}
	b = append(b, "\r\n{\"error\":\""...)
	b = append(b, msg...)
	return append(b, "\"}"...)
}

func statusText(code int) string {
	switch code {
	case 400:
		return "Bad Request"
	case 404:
		return "Not Found"
	case 405:
		return "Method Not Allowed"
	case 408:
		return "Request Timeout"
	case 413:
		return "Payload Too Large"
	case 431:
		return "Request Header Fields Too Large"
	case 501:
		return "Not Implemented"
	case 502:
		return "Bad Gateway"
	case 503:
		return "Service Unavailable"
	case 504:
		return "Gateway Timeout"
	}
	return "Error"
}

// foldEq reports whether b equals the lower-case ASCII s, ignoring case.
func foldEq(b []byte, s string) bool {
	if len(b) != len(s) {
		return false
	}
	for i := range len(b) {
		c := b[i]
		if 'A' <= c && c <= 'Z' {
			c += 'a' - 'A'
		}
		if c != s[i] {
			return false
		}
	}
	return true
}

// atoi parses a non-negative decimal, saturating just above maxBody (int is
// 32 bits on the OLT).
func atoi(b []byte) (int, bool) {
	if len(b) == 0 {
		return 0, false
	}
	n := 0
	for _, c := range b {
		if c < '0' || c > '9' {
			return 0, false
		}
		if n <= maxBody {
			n = n*10 + int(c-'0')
		}
	}
	return n, true
}

func writeAll(fd int, b []byte) bool {
	for len(b) > 0 {
		n, err := unix.SendmsgN(fd, b, nil, nil, sendFlags)
		if err == unix.EINTR {
			continue
		}
		if err != nil || n <= 0 {
			return false
		}
		b = b[n:]
	}
	return true
}
