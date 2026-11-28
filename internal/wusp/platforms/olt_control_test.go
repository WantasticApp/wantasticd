package platforms

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"wantastic-agent/internal/wusp"
)

// oltFake is a minimal FOS web API recording request paths and bodies.
type oltFake struct {
	mu    sync.Mutex
	calls []string
	auth  []map[string]any
}

func newOLTBackendForTest(t *testing.T) (*hostBackend, *oltFake) {
	t.Helper()
	f := &oltFake{auth: []map[string]any{
		{"onuid": "0/1/1", "mode": "sn", "info": "A", "lineid": "1", "desc": ""},
		{"onuid": "0/1/2", "mode": "sn", "info": "B", "lineid": "1", "desc": ""},
	}}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		raw, _ := json.Marshal(body)
		f.mu.Lock()
		defer f.mu.Unlock()
		f.calls = append(f.calls, r.URL.Path+" "+string(raw))
		switch r.URL.Path {
		case "/login/Auth":
			w.Header().Set("Set-Cookie", "_:USERNAME:_=admin; path=/")
			_ = json.NewEncoder(w).Encode(map[string]any{"errCode": "success"})
		case "/goform/getSysStatus":
			_ = json.NewEncoder(w).Encode(map[string]any{"deviceName": "GPON-OLT", "sn": "123", "port": []any{}})
		case "/goform/getOntListConfig":
			_ = json.NewEncoder(w).Encode(map[string]any{"list": f.auth})
		case "/goform/setOntListConfig", "/goform/delOntListConfig", "/goform/setAclListInfo":
			_ = json.NewEncoder(w).Encode(map[string]any{"errCode": "0"})
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	b := newHostBackend(KindOLT, Options{
		StatePath: filepath.Join(t.TempDir(), "state.json"),
		OLTAPIURL: srv.URL,
		CommandRunner: func(context.Context, string, ...string) ([]byte, error) {
			return nil, errors.New("no commands in tests")
		},
	})
	return b, f
}

func (f *oltFake) last(prefix string) string {
	f.mu.Lock()
	defer f.mu.Unlock()
	for i := len(f.calls) - 1; i >= 0; i-- {
		if strings.HasPrefix(f.calls[i], prefix) {
			return f.calls[i]
		}
	}
	return ""
}

func TestOLTBackendAddDeleteThroughRegistry(t *testing.T) {
	b, f := newOLTBackendForTest(t)
	ctx := context.Background()

	initial := wusp.NewMessage()
	initial.Set("OnuID", wusp.String("0/1/5"))
	initial.Set("Info", wusp.String("HWTC5"))
	paths, err := b.Add(ctx, wusp.WUSPOLTPrefix+"ProvisionedONU.", initial)
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) != 1 || paths[0] != wusp.WUSPOLTPrefix+"ProvisionedONU.0/1/5" {
		t.Fatalf("Add paths = %v", paths)
	}
	if got := f.last("/goform/setOntListConfig"); !strings.Contains(got, `"onuid":"0/1/5"`) {
		t.Fatalf("provision call = %q", got)
	}

	if err := b.Delete(ctx, wusp.WUSPOLTPrefix+"ProvisionedONU.2."); err != nil {
		t.Fatal(err)
	}
	if got := f.last("/goform/delOntListConfig"); !strings.Contains(got, `"list":[{`) || !strings.Contains(got, `"onuid":"0/1/2"`) {
		t.Fatalf("delete call = %q", got)
	}
	if err := b.Delete(ctx, wusp.WUSPOLTPrefix+"ProvisionedONU.9."); !errors.Is(err, wusp.ErrUSPPathNotFound) {
		t.Fatalf("missing row: err = %v", err)
	}
	if _, err := b.Add(ctx, wusp.WUSPOLTPrefix+"Syslog.", initial); !errors.Is(err, wusp.ErrUSPPathUnsupported) {
		t.Fatalf("non-addable OLT table: err = %v", err)
	}
}

func TestOLTBackendOperateResultAndEnable(t *testing.T) {
	b, f := newOLTBackendForTest(t)
	ctx := context.Background()

	out, err := b.OLTOperateResult(ctx, wusp.WUSPOLTDescribeControlsCommand, t.TempDir(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if v, ok := out.Get(wusp.WUSPOLTPrefix + "ControlSchema"); !ok || !strings.Contains(wusp.ValueToString(v), `"format":"wusp-olt-controls/1"`) {
		t.Fatalf("ControlSchema output missing")
	}

	// Network commands were unreachable through the hard-coded agent
	// switch; the generic route reaches them.
	in := wusp.NewMessage()
	in.Set("ID", wusp.String("100"))
	in.Set("Name", wusp.String("r1"))
	if _, err := b.OLTOperateResult(ctx, wusp.WUSPOLTNetworkACLAddCommand, "", in); err != nil {
		t.Fatal(err)
	}
	if got := f.last("/goform/setAclListInfo"); !strings.Contains(got, `"remark":"r1"`) {
		t.Fatalf("acl add call = %q", got)
	}

	if err := b.Set(ctx, wusp.WUSPOLTPrefix+"Enable", wusp.Bool(false)); err != nil {
		t.Fatal(err)
	}
	if b.oltEnabled() {
		t.Fatal("Enable=false was not persisted")
	}
	if err := b.Set(ctx, wusp.WUSPOLTPrefix+"Temperature", wusp.Float(1)); !errors.Is(err, wusp.ErrUSPPathUnsupported) {
		t.Fatalf("read-only set: err = %v", err)
	}

	other := newHostBackend(KindLinux, Options{StatePath: filepath.Join(t.TempDir(), "s.json"), CommandRunner: b.commandRunner})
	if _, err := other.OLTOperateResult(ctx, wusp.WUSPOLTRebootCommand, "", nil); !errors.Is(err, wusp.ErrUSPPathUnsupported) {
		t.Fatalf("non-OLT backend: err = %v", err)
	}
}

// Proxy mode: the console sees the OLT's identity, not the companion host's.
func TestOLTProxyIdentity(t *testing.T) {
	b, _ := newOLTBackendForTest(t)
	msg := wusp.NewMessage()
	b.collectOLTStatic(context.Background(), msg)
	for _, p := range []string{"Device.DeviceInfo.HostName", "Device.DeviceInfo.FriendlyName"} {
		if v, ok := msg.Get(p); !ok || wusp.ValueToString(v) != "GPON-OLT" {
			t.Fatalf("%s = %v", p, v)
		}
	}
	if err := b.updateState(func(s *hostState) { s.FriendlyName = "Tower 3 OLT" }); err != nil {
		t.Fatal(err)
	}
	msg = wusp.NewMessage()
	b.collectOLTStatic(context.Background(), msg)
	if v, _ := msg.Get("Device.DeviceInfo.FriendlyName"); wusp.ValueToString(v) != "Tower 3 OLT" {
		t.Fatalf("console FriendlyName not kept: %v", v)
	}
	if err := b.Set(context.Background(), wusp.WUSPOLTPrefix+"AutoSave", wusp.Bool(true)); err != nil {
		t.Fatal(err)
	}
	if st, _ := b.readState(); !st.OLTAutoSave {
		t.Fatal("AutoSave not persisted")
	}
}
