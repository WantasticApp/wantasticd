//go:build ios || wantastic_iosbudget

package budget

// platformDefault is the iOS packet tunnel budget. The system kills the
// extension at a fixed phys_footprint (50 MB on current iOS, see
// apple/ios/README.md); Swift, NetworkExtension and the dyld data of the
// extension take about 10 MB of it, the Go runtime keeps the rest:
//
//   - a 32 MiB soft limit on everything the Go runtime maps (heap,
//     stacks, metadata) and GOGC 50, so steady state stays well below it
//     and a burst makes the GC work harder instead of growing the heap;
//   - WireGuard queues of 256 (4 KB of queue per peer instead of 16 KB:
//     500 peers save 6 MB) and 512 buffers per pool (under 1 MB of packet
//     buffers at the iOS 1700-byte segment size);
//   - no WUSP schema fill (a generated value for every TR-181 parameter,
//     about 75 MB of heap on its own): only collected values are served;
//   - no timed background work: WUSP re-collects only when the controller
//     asks, no speed test, no neighbour cache reads; birthday punching may
//     use at most 32 sockets.
//
// The wantastic_iosbudget tag builds this budget (and the iOS WireGuard
// sizes) into a darwin binary, so the memory soak measures it on a Mac.
var platformDefault = Budget{
	MemoryLimitMB:         32,
	GCPercent:             50,
	WireGuardQueue:        256,
	WireGuardBuffers:      512,
	WUSPSchemaFill:        false,
	WUSPBackgroundRefresh: false,
	SpeedTest:             false,
	LANNeighbors:          false,
	PunchSockets:          32,
}
