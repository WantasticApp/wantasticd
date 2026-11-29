//go:build windows && !nosystray

package runner

import (
	"bytes"
	"image"
	"image/color"
	"image/png"
	"math"

	"github.com/getlantern/systray"
)

func setPlatformExitSymbol(item *systray.MenuItem, active bool) {
	tint := color.NRGBA{R: 112, G: 119, B: 130, A: 255}
	if active {
		tint = color.NRGBA{R: 20, G: 124, B: 235, A: 255}
	}
	item.SetIcon(windowsTrayGlyph("globe", tint))
}

func setPlatformTrayIcons(exit, address, latency, traffic, local, ping *systray.MenuItem) {
	setPlatformExitSymbol(exit, false)
	tint := color.NRGBA{R: 112, G: 119, B: 130, A: 255}
	for i, item := range []*systray.MenuItem{address, latency, traffic, local, ping} {
		item.SetIcon(windowsTrayGlyph([...]string{"globe", "clock", "traffic", "local", "ping"}[i], tint))
	}
}

// Rasterize a small outline glyph in the Win32 menu's icon slot. The native
// menu still controls the font, checkmarks, submenus and keyboard focus.
func windowsTrayGlyph(glyph string, tint color.NRGBA) []byte {
	const size = 16
	img := image.NewNRGBA(image.Rect(0, 0, size, size))
	for y := 0; y < size; y++ {
		for x := 0; x < size; x++ {
			covered := 0
			for sy := 0; sy < 4; sy++ {
				for sx := 0; sx < 4; sx++ {
					if trayGlyphInk(glyph, float64(x)+(float64(sx)+.5)/4, float64(y)+(float64(sy)+.5)/4) {
						covered++
					}
				}
			}
			pixel := tint
			pixel.A = uint8(covered * 255 / 16)
			img.SetNRGBA(x, y, pixel)
		}
	}
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return pngToICO(buf.Bytes(), size)
}

func trayGlyphInk(glyph string, x, y float64) bool {
	radius := math.Hypot(x-8, y-8)
	ring := math.Abs(radius-5.5) < .64
	line := func(x1, y1, x2, y2 float64) bool {
		dx, dy := x2-x1, y2-y1
		part := math.Max(0, math.Min(1, ((x-x1)*dx+(y-y1)*dy)/(dx*dx+dy*dy)))
		return math.Hypot(x-x1-part*dx, y-y1-part*dy) < .66
	}
	switch glyph {
	case "globe":
		return ring || radius < 5.5 && (math.Abs(y-8) < .6 || math.Abs(math.Hypot((x-8)*2.1, y-8)-5.5) < .8)
	case "clock":
		return ring || line(8, 4.5, 8, 8) || line(8, 8, 10.5, 8)
	case "traffic":
		return line(5, 3, 5, 12.5) || line(2.7, 10, 5, 12.5) || line(5, 12.5, 7.3, 10) ||
			line(11, 3.5, 11, 13) || line(8.7, 6, 11, 3.5) || line(11, 3.5, 13.3, 6)
	case "local":
		return line(8, 5, 8, 11) || line(4, 8, 12, 8) || line(4, 8, 4, 11) || line(12, 8, 12, 11) ||
			(x >= 6 && x <= 10 && y >= 2 && y <= 5) || ((math.Abs(x-4) < 1.5 || math.Abs(x-8) < 1.5 || math.Abs(x-12) < 1.5) && y >= 11 && y <= 14)
	case "ping":
		return ring || math.Abs(radius-2.7) < .62 || radius < .8 || line(8, 8, 13, 3)
	}
	return false
}
