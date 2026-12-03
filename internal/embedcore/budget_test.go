package embedcore

import (
	"runtime/debug"
	"testing"

	"wantastic-agent/internal/platform/budget"
)

// TestBudgetOp: the budget request works without a running core, changes
// only the fields it carries, applies the Go limits at once, refuses values
// that cannot run and resets to the build's default.
func TestBudgetOp(t *testing.T) {
	prevLimit, prevGC := debug.SetMemoryLimit(-1), debug.SetGCPercent(-1)
	debug.SetGCPercent(prevGC)
	t.Cleanup(func() {
		budget.Set(budget.Default())
		debug.SetMemoryLimit(prevLimit)
		debug.SetGCPercent(prevGC)
	})
	budget.Set(budget.Default())

	r := call(t, `{"op":"budget"}`)
	if r["ok"] != true || r["budget"] == nil || r["default"] == nil || r["in_use"] == nil {
		t.Fatalf("budget = %v", r)
	}

	r = call(t, `{"op":"budget","memory_limit_mb":40,"gc_percent":70,"speed_test":false}`)
	if r["ok"] != true {
		t.Fatalf("budget set = %v", r)
	}
	b := budget.Current()
	want := budget.Default()
	want.MemoryLimitMB, want.GCPercent, want.SpeedTest = 40, 70, false
	if b != want {
		t.Fatalf("budget = %+v, want %+v", b, want)
	}
	if got := debug.SetMemoryLimit(-1); got != 40<<20 {
		t.Fatalf("memory limit = %d, want %d", got, 40<<20)
	}
	if got := debug.SetGCPercent(70); got != 70 {
		t.Fatalf("GOGC = %d, want 70", got)
	}

	for _, bad := range []string{
		`{"op":"budget","memory_limit_mb":8}`,
		`{"op":"budget","memory_limit_mb":-1}`,
		`{"op":"budget","gc_percent":-5}`,
		`{"op":"budget","wireguard_queue":100000}`,
		`{"op":"budget","speed_test":"yes"}`,
	} {
		if r := call(t, bad); r["ok"] != false {
			t.Fatalf("%s = %v, want an error", bad, r)
		}
	}
	if budget.Current() != want {
		t.Fatal("a refused request changed the budget")
	}

	if r := call(t, `{"op":"budget","reset":true}`); r["ok"] != true || budget.Current() != budget.Default() {
		t.Fatalf("reset = %v, budget %+v", r, budget.Current())
	}
}
