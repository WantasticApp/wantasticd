//go:build android && !wantastic_iosbudget

package budget

// platformDefault is the Android VpnService budget (docs/android-rebuild-plan.md
// §2.10): a 64 MiB soft limit and GOGC 50 for the :tunnel process, every
// feature on. wireguard-go's Android sizes are constants
// (queueconstants_android.go), so the WireGuard fields are not applied.
var platformDefault = Budget{
	MemoryLimitMB:         64,
	GCPercent:             50,
	WUSPSchemaFill:        true,
	WUSPBackgroundRefresh: true,
	SpeedTest:             true,
	LANNeighbors:          true,
	PunchSockets:          256,
}
