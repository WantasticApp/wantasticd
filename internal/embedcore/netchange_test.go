package embedcore

import (
	"encoding/base64"
	"encoding/json"
	"testing"
)

// TestEmbeddedNetworkChanged checks the network.changed op: it needs a
// running core, and the tunnel to the hub keeps carrying traffic after the
// core reopened its sockets for the new path.
func TestEmbeddedNetworkChanged(t *testing.T) {
	requireEmbeddedPlatform(t)
	if r := call(t, `{"op":"network.changed"}`); r["ok"] != false || r["error"] != "the core is not running" {
		t.Fatalf("network.changed while stopped = %v", r)
	}

	clientPriv, clientPub := newKey(t)
	hubPub, hubPort, _ := startHub(t, clientPub)
	tunFD, _ := socketpair(t)
	cfg, _ := json.Marshal(map[string]any{
		"device_id":   "embedcore-netchange-test",
		"private_key": base64.StdEncoding.EncodeToString(clientPriv[:]),
		"server": map[string]any{
			"endpoint":             "127.0.0.1",
			"port":                 hubPort,
			"public_key":           base64.StdEncoding.EncodeToString(hubPub[:]),
			"allowed_ips":          []string{"10.99.0.0/24"},
			"persistent_keepalive": 1,
		},
		"interface":            map[string]any{"addresses": []string{"10.99.0.2/32"}, "mtu": 1380},
		"disable_port_mapping": true,
	})
	if err := start(string(cfg), tunFD, newStateDir(t)); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer stop()

	ping := func(when string) {
		t.Helper()
		pr := call(t, `{"op":"ping","ip":"10.99.0.1","count":5,"interval_ms":100,"timeout_ms":1000}`)
		if res, _ := pr["results"].([]any); pr["ok"] != true || len(res) != 1 || res[0].(map[string]any)["received"].(float64) < 1 {
			t.Fatalf("ping the hub %s = %v", when, pr)
		}
	}
	ping("before the change")
	for range 3 { // a burst, as path updates come
		if r := call(t, `{"op":"network.changed"}`); r["ok"] != true {
			t.Fatalf("network.changed = %v", r)
		}
	}
	ping("after the change")
	if st := call(t, `{"op":"status"}`); st["ok"] != true || st["device_running"] != true {
		t.Fatalf("status after the change = %v", st)
	}
}
