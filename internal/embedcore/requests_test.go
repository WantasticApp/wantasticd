package embedcore

import (
	"encoding/json"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// TestRequestValidation checks the replies to malformed requests and to any
// op while no core runs.
func TestRequestValidation(t *testing.T) {
	if core.session() != nil {
		t.Fatal("a core session is open")
	}
	for _, c := range []struct{ req, err string }{
		{`not json`, "request is not a JSON object"},
		{`[1,2]`, "request is not a JSON object"},
		{`null`, "request is not a JSON object"},
		{`{}`, "missing op"},
		{`{"op":""}`, "missing op"},
		{`{"op":7}`, "missing op"},
		{`{"op":"nope"}`, "unknown op nope"},
		{`{"op":"status"}`, "the core is not running"},
		{`{"op":"connect"}`, "the core is not running"},
	} {
		r := call(t, c.req)
		if r["ok"] != false || r["error"] != c.err {
			t.Errorf("%s = %v, want error %q", c.req, r, c.err)
		}
	}
}

// TestOpsCoverContract checks that every op of docs/embed-core-contract.md
// §9 exists and maps to a local API endpoint with the method its handler takes.
func TestOpsCoverContract(t *testing.T) {
	want := map[string]string{
		"status":            http.MethodGet,
		"connect":           http.MethodPost,
		"disconnect":        http.MethodPost,
		"exitnode.status":   http.MethodGet,
		"exitnode.offer":    http.MethodPost,
		"exitnode.jumpto":   http.MethodPost,
		"exitnode.comeback": http.MethodPost,
		"localaccess":       http.MethodPost,
		"ping":              http.MethodGet,
		"accounts":          http.MethodGet,
		"accounts.add":      http.MethodPost,
		"accounts.use":      http.MethodPost,
		"accounts.remove":   http.MethodPost,
		"accounts.rename":   http.MethodPost,
	}
	for op, method := range want {
		spec, ok := ops[op]
		if !ok {
			t.Errorf("op %s is missing", op)
			continue
		}
		if spec.method != method || !strings.HasPrefix(spec.path, "/api/") {
			t.Errorf("op %s = %s %s", op, spec.method, spec.path)
		}
		// Every POST op changes something the tray shows.
		if method == http.MethodPost && !spec.changes && !strings.HasPrefix(op, "accounts.") {
			t.Errorf("op %s does not signal a state change", op)
		}
	}
	// The args the contract names.
	for op, args := range map[string][]string{
		"exitnode.offer":  {"enabled"},
		"exitnode.jumpto": {"ip", "wait_ms"},
		"localaccess":     {"enabled"},
		"ping":            {"ip", "count"},
		"accounts.use":    {"id"},
		"accounts.remove": {"id"},
		"accounts.rename": {"id", "name"},
	} {
		for _, a := range args {
			if _, ok := ops[op].args[a]; !ok {
				t.Errorf("op %s does not take %s", op, a)
			}
		}
	}
}

func TestQueryValue(t *testing.T) {
	for _, c := range []struct {
		raw string
		v   string
		ok  bool
		err bool
	}{
		{``, "", false, false},
		{`null`, "", false, false},
		{`true`, "on", true, false},
		{`false`, "off", true, false},
		{`3`, "3", true, false},
		{`2500`, "2500", true, false},
		{`1.5`, "1.5", true, false},
		{`12345678901234567890`, "12345678901234567890", true, false},
		{`"10.6.85.97"`, "10.6.85.97", true, false},
		{`""`, "", true, false},
		{`[1]`, "", false, true},
		{`{"a":1}`, "", false, true},
	} {
		v, ok, err := queryValue(json.RawMessage(c.raw))
		if v != c.v || ok != c.ok || (err != nil) != c.err {
			t.Errorf("queryValue(%s) = %q, %v, %v", c.raw, v, ok, err)
		}
	}
}

func TestReply(t *testing.T) {
	decode := func(b []byte) map[string]any {
		t.Helper()
		var m map[string]any
		if err := json.Unmarshal(b, &m); err != nil {
			t.Fatalf("%s: %v", b, err)
		}
		return m
	}
	for _, c := range []struct {
		code int
		body string
		ok   bool
		err  string
	}{
		{200, ``, true, ""},
		{204, "\n", true, ""},
		{200, `{"connected":true}`, true, ""},
		{200, `{"ok":false,"error":"busy"}`, false, "busy"},
		{200, `{"ok":true}`, true, ""},
		{409, `{"ok":true,"error":"conflict"}`, false, "conflict"},
		{409, `{"connected":false}`, false, "Conflict"},
		{403, "forbidden: POST required\n", false, "forbidden: POST required"},
		{500, ``, false, "Internal Server Error"},
		{405, `[1]`, false, "[1]"},
	} {
		m := decode(reply(c.code, []byte(c.body)))
		if m["ok"] != c.ok {
			t.Errorf("reply(%d, %q) ok = %v", c.code, c.body, m["ok"])
		}
		if c.err != "" && m["error"] != c.err {
			t.Errorf("reply(%d, %q) error = %v, want %q", c.code, c.body, m["error"], c.err)
		}
	}
	// The endpoint's own fields come through.
	if m := decode(reply(200, []byte(`{"connected":true,"ips":["10.6.85.98/32"]}`))); m["connected"] != true || len(m["ips"].([]any)) != 1 {
		t.Errorf("fields lost: %v", m)
	}
}

func TestWriteConfig(t *testing.T) {
	path := filepath.Join(t.TempDir(), configFileName)
	if err := writeConfig(path, []byte(`not json`)); err == nil {
		t.Fatal("a non-JSON configuration was written")
	}
	if err := writeConfig(path, []byte(`[1]`)); err == nil {
		t.Fatal("a non-object configuration was written")
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("rejected configuration left a file: %v", err)
	}
	if err := writeConfig(path, []byte(`{"device_id":"a"}`)); err != nil {
		t.Fatal(err)
	}
	// The same content leaves the file alone (the core may have saved
	// settings into it since).
	old := time.Now().Add(-time.Hour)
	if err := os.Chtimes(path, old, old); err != nil {
		t.Fatal(err)
	}
	if err := writeConfig(path, []byte(`{"device_id":"a"}`)); err != nil {
		t.Fatal(err)
	}
	if fi, _ := os.Stat(path); !fi.ModTime().Equal(old) {
		t.Fatal("an identical configuration was rewritten")
	}
	if err := writeConfig(path, []byte(`{"device_id":"b"}`)); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(path); string(b) != `{"device_id":"b"}` {
		t.Fatalf("configuration = %s", b)
	}
	if fi, _ := os.Stat(path); fi.Mode().Perm() != 0o600 {
		t.Fatalf("configuration mode = %v", fi.Mode())
	}
	if _, err := os.Stat(path + ".tmp"); !os.IsNotExist(err) {
		t.Fatal("temporary file left behind")
	}
}

// TestOpenLogRotates checks that the core log stays in the state directory
// and is moved aside once it passes logRotateSize.
func TestOpenLogRotates(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, logFileName)
	if err := os.WriteFile(path, make([]byte, logRotateSize+1), 0o600); err != nil {
		t.Fatal(err)
	}
	var e engine
	e.openLog(dir)
	t.Cleanup(func() {
		log.SetOutput(os.Stderr)
		if e.logFile != nil {
			e.logFile.Close()
		}
	})
	if fi, err := os.Stat(path + ".1"); err != nil || fi.Size() != logRotateSize+1 {
		t.Fatalf("rotated log: %v", err)
	}
	if fi, err := os.Stat(path); err != nil || fi.Size() != 0 {
		t.Fatalf("new log: %v", err)
	}
	// A small log is appended to.
	e.openLog(dir)
	if _, err := os.Stat(path + ".1"); err != nil {
		t.Fatal(err)
	}
}

// fakeSettings is an event hub of its own (not the core's) that reads
// settings from a variable, and the events it delivered.
type fakeSettings struct {
	hub *eventHub
	mu  sync.Mutex
	doc []byte
	got []string
}

func newFakeSettings() *fakeSettings {
	f := &fakeSettings{doc: []byte(`{"a":1}`)}
	f.hub = &eventHub{kick: make(chan struct{}, 1), snapshot: func() []byte {
		f.mu.Lock()
		defer f.mu.Unlock()
		return f.doc
	}}
	f.hub.setHook(f.record)
	return f
}

func (f *fakeSettings) record(kind string) {
	f.mu.Lock()
	f.got = append(f.got, kind)
	f.mu.Unlock()
}

func (f *fakeSettings) set(doc string) {
	f.mu.Lock()
	f.doc = []byte(doc)
	f.mu.Unlock()
}

// settle waits until the hub had time to deliver and returns what came.
func (f *fakeSettings) settle() []string {
	time.Sleep(4 * eventSettle)
	f.mu.Lock()
	defer f.mu.Unlock()
	out := f.got
	f.got = nil
	return out
}

// TestEventHub checks the delivery rules the extension relies on: bursts
// collapse, a settings event that would show the host what it already read
// is dropped, and a new callback always gets the next settings event.
func TestEventHub(t *testing.T) {
	f := newFakeSettings()
	events := f.hub

	// Nothing read yet: the settings event is delivered.
	events.notify(eventSettings)
	if got := f.settle(); !slices.Equal(got, []string{eventSettings}) {
		t.Fatalf("first settings event = %v", got)
	}

	// The host read the current document: the same settings are not sent.
	events.sawSettings([]byte(`{"a":1}`))
	events.notify(eventSettings)
	if got := f.settle(); len(got) != 0 {
		t.Fatalf("unchanged settings delivered %v", got)
	}

	// They changed: delivered once for a burst.
	f.set(`{"a":2}`)
	for range 20 {
		events.notify(eventSettings)
	}
	if got := f.settle(); !slices.Equal(got, []string{eventSettings}) {
		t.Fatalf("burst = %v", got)
	}

	// State events are always delivered, once per burst, after settings.
	events.sawSettings([]byte(`{"a":2}`))
	f.set(`{"a":3}`)
	for range 5 {
		events.notify(eventState)
		events.notify(eventSettings)
	}
	if got := f.settle(); !slices.Equal(got, []string{eventSettings, eventState}) {
		t.Fatalf("mixed burst = %v", got)
	}

	// Unknown kinds are ignored.
	events.notify("other")
	if got := f.settle(); len(got) != 0 {
		t.Fatalf("unknown kind delivered %v", got)
	}

	// A new callback has applied nothing: the same settings go out again.
	events.sawSettings([]byte(`{"a":3}`))
	events.setHook(f.record)
	events.notify(eventSettings)
	if got := f.settle(); !slices.Equal(got, []string{eventSettings}) {
		t.Fatalf("after a new callback = %v", got)
	}

	// No callback: nothing is delivered and nothing blocks.
	events.setHook(nil)
	events.notify(eventSettings)
	events.notify(eventState)
	if got := f.settle(); len(got) != 0 {
		t.Fatalf("delivered without a callback: %v", got)
	}
}
