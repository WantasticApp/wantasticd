package device

import (
	"time"

	wgdevice "wantastic-agent/internal/device/wireguard-go/device"
)

// The connected time shown in the trays restarts when the hub link comes
// back after an outage, not only when the device starts: a sleep, a
// network change or a hub restart drops the link while the device keeps
// running. WireGuard re-handshakes every 2 minutes while the link is up
// and rejects a session after 3, so no handshake for longer than
// hubLinkDownAfter means the link was down.
const (
	hubLinkDownAfter  = 3 * time.Minute
	hubLinkCheckEvery = 10 * time.Second
)

// hubLink tracks whether the hub link is up, from the hub peer's handshake
// times.
type hubLink struct {
	down bool
}

// observe takes the hub's last handshake at now and returns the time the
// link came back, or the zero time when it did not just come back.
func (l *hubLink) observe(lastHandshake, now time.Time) time.Time {
	if lastHandshake.IsZero() || now.Sub(lastHandshake) > hubLinkDownAfter {
		l.down = true
		return time.Time{}
	}
	if l.down {
		l.down = false
		return lastHandshake
	}
	return time.Time{}
}

// watchHubLink restarts connectedAt whenever the hub link comes back,
// until the device stops or is replaced. The first handshake after a start
// also sets it, so the timer counts from when the hub actually answered.
func (d *Device) watchHubLink(wd *wgdevice.Device, hub wgdevice.NoisePublicKey) {
	link := hubLink{down: true}
	t := time.NewTicker(hubLinkCheckEvery)
	defer t.Stop()
	check := func() bool {
		d.mu.RLock()
		alive := d.running && d.device == wd
		d.mu.RUnlock()
		if !alive {
			return false
		}
		var last time.Time
		if p := wd.LookupPeer(hub); p != nil {
			last = p.LastHandshake()
		}
		if back := link.observe(last, time.Now()); !back.IsZero() {
			d.mu.Lock()
			if d.running && d.device == wd {
				d.connectedAt = back
			}
			d.mu.Unlock()
		}
		return true
	}
	for check() {
		<-t.C
	}
}
