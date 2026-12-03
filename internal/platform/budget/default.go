//go:build !ios && !android && !wantastic_iosbudget

package budget

// platformDefault is the daemon's behaviour: no limits, every feature on.
// 256 punch sockets is the bound the P2P design gives birthday punching.
var platformDefault = Budget{
	WUSPSchemaFill:        true,
	WUSPBackgroundRefresh: true,
	SpeedTest:             true,
	LANNeighbors:          true,
	PunchSockets:          256,
}
