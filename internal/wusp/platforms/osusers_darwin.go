//go:build darwin && !embedcore_apple

// The macOS App Store app's core (make apple-core, ios-core: -tags
// embedcore_apple) never offers the account tools (no subprocesses in the
// app extension), so it is built with osusers_stub.go instead and links no
// dscl/sysadminctl code.

package platforms

import (
	"wantastic-agent/internal/wusp/osusers"
)

// osUsersSupported: macOS exposes its local accounts through OpenDirectory's
// local node and its sessions through the utmpx table, both readable, and the
// account actions through the system tools.
const osUsersSupported = true

func newOSUsersBackend(run CommandRunner) osusers.Backend {
	if run == nil {
		return nil
	}
	return osusers.NewMacBackend(osusers.Runner(run), nil)
}
