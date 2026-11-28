package agent

import (
	"context"
	"path/filepath"
	"testing"

	"wantastic-agent/internal/wusp"
)

// An explicit Get of a subtree runs the on-demand refresher and replaces
// that subtree (rows that disappeared are dropped); other paths stay.
func TestDataModelCacheOnDemandReplacesSubtree(t *testing.T) {
	c := &persistentDataModelCache{path: filepath.Join(t.TempDir(), "c")}
	base := wusp.NewMessage()
	base.Set("Device.WUSP_OLT.Security.ACL.IPRule.1.ACLID", wusp.String("old1"))
	base.Set("Device.WUSP_OLT.Security.ACL.IPRule.2.ACLID", wusp.String("old2"))
	base.Set("Device.WUSP_OLT.Status", wusp.String("ok"))
	c.msg = base
	var asked []string
	c.onDemand = func(_ context.Context, paths []string) (*wusp.Message, []string) {
		asked = paths
		m := wusp.NewMessage()
		m.Set("Device.WUSP_OLT.Security.ACL.IPRule.1.ACLID", wusp.String("new1"))
		return m, []string{"Device.WUSP_OLT.Security.ACL.IPRule."}
	}
	got, err := c.Collect(context.Background(), "Device.WUSP_OLT.Security.ACL.IPRule.")
	if err != nil {
		t.Fatal(err)
	}
	if len(asked) != 1 || len(got.Fields) != 1 {
		t.Fatalf("asked=%v got=%v", asked, got.Fields)
	}
	if v, _ := c.Value("Device.WUSP_OLT.Security.ACL.IPRule.1.ACLID"); wusp.ValueToString(v) != "new1" {
		t.Fatalf("not refreshed: %v", v)
	}
	if _, ok := c.Value("Device.WUSP_OLT.Security.ACL.IPRule.2.ACLID"); ok {
		t.Fatal("vanished row kept")
	}
	if _, ok := c.Value("Device.WUSP_OLT.Status"); !ok {
		t.Fatal("unrelated path dropped")
	}
	// A cold cache never runs it (the full warm-up comes first).
	cold := &persistentDataModelCache{path: filepath.Join(t.TempDir(), "c"), onDemand: c.onDemand, backend: emptyBackend{}}
	asked = nil
	cold.Collect(context.Background(), "Device.WUSP_OLT.Security.ACL.IPRule.")
	if asked != nil {
		t.Fatal("on-demand ran on a cold cache")
	}
	// A whole-model read (no paths) never runs it.
	asked = nil
	c.Collect(context.Background())
	if asked != nil {
		t.Fatal("on-demand ran for a full read")
	}
}

type emptyBackend struct{}

func (emptyBackend) Collect(context.Context, ...string) (*wusp.Message, error) {
	m := wusp.NewMessage()
	m.Set("Device.WUSP_OLT.Status", wusp.String("ok"))
	return m, nil
}
func (emptyBackend) Set(context.Context, string, wusp.Value) error { return nil }
func (emptyBackend) Delete(context.Context, ...string) error       { return nil }
