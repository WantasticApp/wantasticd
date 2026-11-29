//go:build linux && cgo && (amd64 || arm64) && !nosystray

package runner

import "github.com/getlantern/systray"

func setPlatformExitSymbol(*systray.MenuItem, bool)           {}
func setPlatformTrayIcons(_, _, _, _, _, _ *systray.MenuItem) {}
