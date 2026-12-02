package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"strings"

	"wantastic-agent/internal/agent"
)

// opSpec maps a wt_request op onto the daemon's local API endpoint that
// implements it. args maps request fields to that endpoint's query
// parameters.
type opSpec struct {
	method string
	path   string
	args   map[string]string
	// changes marks ops after which the tunnel state may have changed.
	changes bool
}

// ops mirrors the routes of agent.NewAPIServer one to one
// (apple/CONTRACT.md A.6); the handlers there do the work.
var ops = map[string]opSpec{
	"status":            {method: http.MethodGet, path: "/api/status"},
	"connect":           {method: http.MethodPost, path: "/api/connect", changes: true},
	"disconnect":        {method: http.MethodPost, path: "/api/disconnect", changes: true},
	"exitnode.status":   {method: http.MethodGet, path: "/api/exitnode"},
	"exitnode.offer":    {method: http.MethodPost, path: "/api/exitnode/offer", args: map[string]string{"enabled": "enabled"}, changes: true},
	"exitnode.jumpto":   {method: http.MethodPost, path: "/api/exitnode/jumpto", args: map[string]string{"ip": "ip", "wait_ms": "wait"}, changes: true},
	"exitnode.comeback": {method: http.MethodPost, path: "/api/exitnode/comeback", changes: true},
	"localaccess":       {method: http.MethodPost, path: "/api/localaccess", args: map[string]string{"enabled": "enabled"}, changes: true},
	"ping": {method: http.MethodGet, path: "/api/ping", args: map[string]string{
		"ip": "target", "target": "target", "count": "count", "interval_ms": "interval", "timeout_ms": "timeout",
	}},
	"accounts":        {method: http.MethodGet, path: "/api/accounts"},
	"accounts.add":    {method: http.MethodPost, path: "/api/accounts/add", args: map[string]string{"name": "name", "server": "server"}},
	"accounts.use":    {method: http.MethodPost, path: "/api/accounts/use", args: map[string]string{"id": "id"}},
	"accounts.remove": {method: http.MethodPost, path: "/api/accounts/remove", args: map[string]string{"id": "id"}},
	"accounts.rename": {method: http.MethodPost, path: "/api/accounts/rename", args: map[string]string{"id": "id", "name": "name"}},
}

// request answers one wt_request: {"op": "...", ...args} in,
// {"ok": bool, "error": "...", ...result} out, where result is the body the
// daemon's endpoint returns.
func request(raw []byte) (out []byte) {
	defer func() {
		if r := recover(); r != nil {
			log.Printf("Core request panicked: %v", r)
			out = errorReply(fmt.Sprintf("internal error: %v", r))
		}
	}()
	var req map[string]json.RawMessage
	if err := json.Unmarshal(raw, &req); err != nil || req == nil {
		return errorReply("request is not a JSON object")
	}
	var op string
	if err := json.Unmarshal(req["op"], &op); err != nil || op == "" {
		return errorReply("missing op")
	}
	if op == opNetworkChanged {
		return networkChanged()
	}
	spec, ok := ops[op]
	if !ok {
		return errorReply("unknown op " + op)
	}
	agt := running()
	if agt == nil {
		if core.session() == nil {
			return errorReply("the core is not running")
		}
		if op != "connect" {
			return errorReply("no account is running (it could not start); connect to try again")
		}
		// After an account switch where neither account started, connect
		// starts the active account again.
		var err error
		if agt, err = core.restart(); err != nil {
			events.notify(eventState)
			return errorReply(err.Error())
		}
	}
	q := url.Values{}
	for field, param := range spec.args {
		v, ok, err := queryValue(req[field])
		if err != nil {
			return errorReply(field + ": " + err.Error())
		}
		if ok {
			q.Add(param, v)
		}
	}
	code, body := serve(agt, spec.method, spec.path, q)
	if spec.changes {
		events.notify(eventState)
	}
	return reply(code, body)
}

// opNetworkChanged is sent by the extension when NWPathMonitor reports a new
// network path (apple/CONTRACT.md, P2P section). It has no local API
// endpoint: the daemon has no path monitor to forward.
const opNetworkChanged = "network.changed"

// networkChanged reopens the tunnel's sockets on the new path and has P2P
// gather its candidates and punch again at once. Without a running agent
// there is nothing to move, which is not an error.
func networkChanged() []byte {
	if core.session() == nil {
		return errorReply("the core is not running")
	}
	agt := running()
	if agt == nil {
		return mustJSON(map[string]any{"ok": true})
	}
	if err := agt.NetworkChanged(); err != nil {
		return errorReply(err.Error())
	}
	return mustJSON(map[string]any{"ok": true})
}

// serve runs one local API request through the agent's handler in-process.
// State changes carry the control header the handler requires, as the CLI
// and the tray send it.
func serve(agt *agent.Agent, method, path string, q url.Values) (int, []byte) {
	u := url.URL{Scheme: "http", Host: "127.0.0.1", Path: path, RawQuery: q.Encode()}
	r, err := http.NewRequestWithContext(context.Background(), method, u.String(), nil)
	if err != nil {
		return http.StatusBadRequest, []byte(err.Error())
	}
	if method == http.MethodPost {
		r.Header.Set(agent.ControlHeader, "1")
	}
	w := &responseRecorder{header: http.Header{}}
	agt.LocalAPI().ServeHTTP(w, r)
	if w.code == 0 {
		w.code = http.StatusOK
	}
	return w.code, w.body.Bytes()
}

// queryValue turns a JSON request field into a query value: booleans as
// on/off, numbers and strings as written. ok is false for absent or null.
func queryValue(raw json.RawMessage) (v string, ok bool, err error) {
	if len(raw) == 0 {
		return "", false, nil
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var x any
	if err := dec.Decode(&x); err != nil {
		return "", false, err
	}
	switch t := x.(type) {
	case nil:
		return "", false, nil
	case bool:
		if t {
			return "on", true, nil
		}
		return "off", true, nil
	case json.Number:
		return t.String(), true, nil
	case string:
		return t, true, nil
	}
	return "", false, fmt.Errorf("must be a string, number or boolean")
}

// reply merges ok (and error) into the endpoint's JSON body. Endpoints that
// answer with plain text (http.Error) become {"ok": false, "error": text}.
func reply(code int, body []byte) []byte {
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(body, &obj); err != nil || obj == nil {
		msg := strings.TrimSpace(string(body))
		if code < 300 && msg == "" {
			return mustJSON(map[string]any{"ok": true})
		}
		if msg == "" {
			msg = http.StatusText(code)
		}
		return errorReply(msg)
	}
	ok := code < 300
	if raw, has := obj["ok"]; has {
		var v bool
		if json.Unmarshal(raw, &v) == nil {
			ok = ok && v
		}
	}
	obj["ok"] = mustJSON(ok)
	if !ok {
		var msg string
		_ = json.Unmarshal(obj["error"], &msg)
		if msg == "" {
			obj["error"] = mustJSON(http.StatusText(code))
		}
	}
	return mustJSON(obj)
}

func errorReply(msg string) []byte {
	return mustJSON(map[string]any{"ok": false, "error": msg})
}

func mustJSON(v any) []byte {
	b, err := json.Marshal(v)
	if err != nil {
		return []byte(`{"ok":false,"error":"encode reply"}`)
	}
	return b
}

// responseRecorder collects a handler's response.
type responseRecorder struct {
	header http.Header
	code   int
	body   bytes.Buffer
}

func (w *responseRecorder) Header() http.Header { return w.header }

func (w *responseRecorder) WriteHeader(code int) {
	if w.code == 0 {
		w.code = code
	}
}

func (w *responseRecorder) Write(b []byte) (int, error) {
	if w.code == 0 {
		w.code = http.StatusOK
	}
	return w.body.Write(b)
}
