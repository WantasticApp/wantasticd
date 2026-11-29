//go:build (windows || (linux && cgo && (amd64 || arm64))) && !nosystray

package runner

import (
	"runtime"

	"github.com/getlantern/systray"
)

func styleDarwinTray(*systray.MenuItem, *systray.MenuItem, *systray.MenuItem, *systray.MenuItem, *systray.MenuItem) {
}
func setDarwinTrayStatus(*systray.MenuItem, string, int)       {}
func setDarwinRootSymbol(*systray.MenuItem, string, int, bool) {}

// The menu open/close hooks, native switches and large images are macOS
// only; elsewhere the menu refreshes on its timer. Windows closes the menu on
// every click, so keep-open rows and switches ask the (patched) menu library
// to reopen it where it was.
const trayKnowsMenuOpen = false

func watchMenu(*systray.MenuItem, func(), func()) {}

func keepMenuOpen(items ...*systray.MenuItem) {
	for _, item := range items {
		item.KeepMenuOpen()
	}
}

func menuSwitch(items ...*systray.MenuItem) { keepMenuOpen(items...) }

// Rows are plain menu items here: the menu is not redrawn live while open, so
// a title change cannot make it flicker.
func bindRow(*systray.MenuItem, string, bool, bool, ...string) {}

func setRowText(item *systray.MenuItem, text string) { setTitle(item, text) }

func setRowTip(item *systray.MenuItem, tip string) { setTooltip(item, tip) }

// setMenuImage reports false: the menu library draws item images at 16 px,
// too small for a QR code.
func setMenuImage(*systray.MenuItem, []byte, int) bool { return false }

// menuTrash reports false: rows cannot carry their own bin here, so the
// Account submenu lists removable accounts under "Remove an account".
func menuTrash(*systray.MenuItem, bool, bool, func()) bool { return false }

func rowsCarryTrash() bool { return false }

// trashMenuIcon is the bin beside each "Remove an account" entry, in the
// format the menu library wants (.ico on Windows).
func trashMenuIcon() []byte {
	png := trashIconPNG(16)
	if runtime.GOOS == "windows" {
		return pngToICO(png, 16)
	}
	return png
}
