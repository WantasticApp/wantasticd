package embedcore

import (
	"encoding/json"
	"log"
	"net/http"
	"net/url"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"wantastic-agent/internal/device"
	"wantastic-agent/pkg/version"
)

// The diagnostics op answers what a support request needs and the shell
// cannot read inside the App Group container: the last lines of the core's
// log, the P2P client's per-peer state and events, the status and how
// often the host reported a network change. It never carries a private key:
// the core logs none, P2P diagnostics hold public keys only, and a log line
// that mentions one anyway is withheld.

// diagLogLines is how many log lines the diagnostics keep.
const diagLogLines = 2000

// logRing keeps the last diagLogLines lines written to the core's log.
type logRing struct {
	mu      sync.Mutex
	lines   [diagLogLines]string
	next    int
	full    bool
	partial []byte
}

var coreLog = &logRing{}

// The ring hears the log from the first line, before wt_start opens the log
// file (claims run before it); openLog keeps it in the writers it installs.
func init() { log.SetOutput(logWriters(nil)) }

// logWriters is the log's destination: stderr, the ring and, once open, the
// log file.
func logWriters(f *os.File) *multiWriter {
	if f == nil {
		return &multiWriter{os.Stderr, coreLog}
	}
	return &multiWriter{os.Stderr, f, coreLog}
}

// multiWriter is io.MultiWriter that keeps writing after one writer fails:
// a full disk must not cost the in-memory ring its lines.
type multiWriter []interface{ Write([]byte) (int, error) }

func (m *multiWriter) Write(p []byte) (int, error) {
	for _, w := range *m {
		_, _ = w.Write(p)
	}
	return len(p), nil
}

func (r *logRing) Write(p []byte) (int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	n := len(p)
	for len(p) > 0 {
		i := strings.IndexByte(string(p), '\n')
		if i < 0 {
			if len(r.partial) < 4096 {
				r.partial = append(r.partial, p...)
			}
			break
		}
		line := p[:i]
		if len(r.partial) > 0 {
			line = append(r.partial, line...)
			r.partial = r.partial[:0]
		}
		r.add(string(line))
		p = p[i+1:]
	}
	return n, nil
}

func (r *logRing) add(line string) {
	r.lines[r.next] = line
	r.next++
	if r.next == len(r.lines) {
		r.next, r.full = 0, true
	}
}

// snapshot returns the kept lines oldest first, any that mention a private
// key replaced.
func (r *logRing) snapshot() []string {
	r.mu.Lock()
	var out []string
	if r.full {
		out = make([]string, 0, len(r.lines))
		out = append(out, r.lines[r.next:]...)
		out = append(out, r.lines[:r.next]...)
	} else {
		out = append([]string(nil), r.lines[:r.next]...)
	}
	r.mu.Unlock()
	for i, line := range out {
		if mentionsPrivateKey(line) {
			out[i] = "[line withheld from diagnostics: it mentions a private key]"
		}
	}
	return out
}

func mentionsPrivateKey(line string) bool {
	l := strings.ToLower(line)
	return strings.Contains(l, "private_key") || strings.Contains(l, "privatekey") || strings.Contains(l, "private key")
}

// netChanges counts the network.changed ops the host sent.
var netChanges struct {
	count atomic.Uint64
	mu    sync.Mutex
	last  time.Time
	why   string
}

func noteNetworkChanged(reason string) {
	netChanges.count.Add(1)
	netChanges.mu.Lock()
	netChanges.last, netChanges.why = time.Now(), reason
	netChanges.mu.Unlock()
}

// diagnostics answers the "diagnostics" op. It also works while the core is
// stopped (the log is then all there is).
func diagnostics(map[string]json.RawMessage) []byte {
	out := map[string]any{
		"ok":           true,
		"generated_at": time.Now().UTC().Format(time.RFC3339),
		"version":      version.Version,
		"commit":       version.Commit,
		"os":           runtime.GOOS,
		"arch":         runtime.GOARCH,
		"go":           runtime.Version(),
		"running":      core.session() != nil,
	}
	netChanges.mu.Lock()
	nc := map[string]any{"count": netChanges.count.Load()}
	if !netChanges.last.IsZero() {
		nc["last"] = netChanges.last.UTC().Format(time.RFC3339)
		nc["last_reason"] = netChanges.why
	}
	netChanges.mu.Unlock()
	out["network_changed"] = nc
	sent, unrouted, replies := device.EmbeddedPingStats()
	out["pings"] = map[string]uint64{"sent": sent, "unrouted": unrouted, "replies": replies}

	if agt := running(); agt != nil {
		if code, body := serve(agt, http.MethodGet, "/api/status", url.Values{}); code < 300 && json.Valid(body) {
			out["status"] = json.RawMessage(redactJSON(body))
		}
		if p2p := agt.P2PDiagnostics(); p2p != nil {
			out["p2p"] = p2p
		}
	}
	out["log"] = coreLog.snapshot()
	return mustJSON(out)
}

// redactJSON drops any "private_key" field from a JSON object, at any depth.
func redactJSON(b []byte) []byte {
	var v any
	if json.Unmarshal(b, &v) != nil {
		return b
	}
	var walk func(any)
	walk = func(x any) {
		switch t := x.(type) {
		case map[string]any:
			for k, val := range t {
				if mentionsPrivateKey(k) {
					delete(t, k)
					continue
				}
				walk(val)
			}
		case []any:
			for _, val := range t {
				walk(val)
			}
		}
	}
	walk(v)
	if r, err := json.Marshal(v); err == nil {
		return r
	}
	return b
}
