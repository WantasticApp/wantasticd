// Package budget holds the resource budget of an embedded core: the Go
// memory limit and GC target, the WireGuard queue and pool sizes, and which
// optional background features run. An iOS packet tunnel extension is
// killed by the system at a fixed memory footprint (apple/ios/README.md),
// so the iOS core starts with a tight budget; every other build starts with
// the daemon's behaviour. The host changes it with the "budget" request
// (internal/embedcore), before wt_start or while the core runs.
//
// It is a leaf package: the agent, the WUSP collectors and the engine read
// it without importing each other.
package budget

import "sync/atomic"

// Budget is the resource budget. Zero numbers mean "the platform's default"
// where the field says so.
type Budget struct {
	// MemoryLimitMB is the Go runtime's soft memory limit
	// (debug.SetMemoryLimit) in MiB; 0: none.
	MemoryLimitMB int `json:"memory_limit_mb"`
	// GCPercent is GOGC (debug.SetGCPercent); 0: Go's default, 100.
	GCPercent int `json:"gc_percent"`
	// WireGuardQueue is the length of each peer's inbound and outbound
	// WireGuard queue and of the device queues; WireGuardBuffers caps the
	// packet buffers of each WireGuard pool (a sender waits for a free one).
	// They take effect at the next tunnel start, and only where the
	// WireGuard sizes are variables (iOS); elsewhere they report the
	// compiled-in sizes.
	WireGuardQueue   int `json:"wireguard_queue"`
	WireGuardBuffers int `json:"wireguard_buffers"`
	// WUSPSchemaFill pre-fills the WUSP model with a generated value for
	// every TR-181 parameter at start, so a read of a path no collector
	// serves still answers. It costs about 75 MB of heap; without it only
	// collected values are served.
	WUSPSchemaFill bool `json:"wusp_schema_fill"`
	// WUSPBackgroundRefresh re-collects the WUSP data model on a timer.
	// Off, the collectors run only when the controller asks (a console page
	// open on this device, a read): the model is still served.
	WUSPBackgroundRefresh bool `json:"wusp_background_refresh"`
	// SpeedTest runs the daily public internet speed test (WUSP network
	// capacity). It moves tens of MB over the uplink (cellular included).
	SpeedTest bool `json:"speed_test"`
	// LANNeighbors reads the OS neighbour (ARP/NDP) caches for
	// Device.WUSP_Neighbors. It is a passive read, never a scan.
	LANNeighbors bool `json:"lan_neighbors"`
	// PunchSockets caps the extra UDP sockets one NAT-traversal attempt may
	// open (bounded birthday punching); 0: none. No rung opens extra sockets
	// yet; the cap is here so the one that will reads it.
	PunchSockets int `json:"punch_sockets"`
}

var current atomic.Pointer[Budget]

func init() {
	b := Default()
	current.Store(&b)
}

// Default is the budget a core of this build starts with.
func Default() Budget { return platformDefault }

// Current returns the budget in force.
func Current() Budget { return *current.Load() }

// Set replaces the budget in force. The caller applies what is not read
// live (the Go runtime limits, the WireGuard sizes).
func Set(b Budget) { current.Store(&b) }
