package embedcore

import (
	"encoding/json"
	"fmt"
	"log"
	"math"
	"runtime/debug"

	"wantastic-agent/internal/platform/budget"
)

// The resource budget of the core (internal/platform/budget). The iOS core
// starts with the iOS budget; the host reads and changes it with the
// "budget" request, before wt_start or while the core runs:
//
//	{"op":"budget"}                                  -> the budget in force
//	{"op":"budget","memory_limit_mb":28,"speed_test":false}
//	                                                 -> changes those fields
//	{"op":"budget","reset":true}                     -> the build's default
//
// The Go limits apply at once, the feature switches at their next run, the
// WireGuard sizes at the next tunnel start. The reply is the budget in force
// with "ok", the build's "default" and the WireGuard sizes "in_use".

// CurrentBudget returns the budget in force.
func CurrentBudget() budget.Budget { return budget.Current() }

// applyBudget applies the parts of b the Go runtime and WireGuard hold.
func applyBudget(b budget.Budget) {
	limit := int64(math.MaxInt64) // none, Go's default
	if b.MemoryLimitMB > 0 {
		limit = int64(b.MemoryLimitMB) << 20
	}
	debug.SetMemoryLimit(limit)
	gc := b.GCPercent
	if gc == 0 {
		gc = 100
	}
	debug.SetGCPercent(gc)
	setWireGuardSizes(b.WireGuardQueue, b.WireGuardBuffers)
}

// budgetOp answers the "budget" request.
func budgetOp(req map[string]json.RawMessage) []byte {
	b := budget.Current()
	var reset bool
	if err := decodeArgs(req, &struct {
		Reset *bool `json:"reset"`
	}{&reset}); err != nil {
		return errorReply(err.Error())
	}
	if reset {
		b = budget.Default()
	}
	// Only the fields present change.
	if err := decodeArgs(req, &b); err != nil {
		return errorReply(err.Error())
	}
	if err := validBudget(b); err != nil {
		return errorReply(err.Error())
	}
	changed := b != budget.Current()
	budget.Set(b)
	if changed {
		applyBudget(b)
		log.Printf("Core budget: %+v", b)
	}
	queue, buffers, segment := wireguardQueueSizes()
	return mustJSON(map[string]any{
		"ok":      true,
		"budget":  b,
		"default": budget.Default(),
		"in_use": map[string]int{
			"wireguard_queue":   queue,
			"wireguard_buffers": buffers,
			"max_segment_size":  segment,
		},
	})
}

func validBudget(b budget.Budget) error {
	switch {
	case b.MemoryLimitMB < 0:
		return fmt.Errorf("memory_limit_mb must be 0 (none) or more")
	case b.MemoryLimitMB > 0 && b.MemoryLimitMB < 16:
		return fmt.Errorf("memory_limit_mb below 16 leaves the core no room to run")
	case b.GCPercent < -1:
		return fmt.Errorf("gc_percent must be -1 (off), 0 (default) or more")
	case b.WireGuardQueue < 0 || b.WireGuardQueue > 4096:
		return fmt.Errorf("wireguard_queue must be 0 (default) to 4096")
	case b.WireGuardBuffers < 0 || b.WireGuardBuffers > 65536:
		return fmt.Errorf("wireguard_buffers must be 0 (default) to 65536")
	case b.PunchSockets < 0 || b.PunchSockets > 1024:
		return fmt.Errorf("punch_sockets must be 0 to 1024")
	}
	return nil
}
