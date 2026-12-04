package device

import (
	"testing"
	"time"
)

func TestHubLinkRestartsConnectedTimeAfterOutage(t *testing.T) {
	t0 := time.Unix(1_800_000_000, 0)
	var l hubLink
	l.down = true // as at start

	if got := l.observe(time.Time{}, t0); !got.IsZero() {
		t.Fatal("no handshake yet must not set a connected time")
	}
	if got := l.observe(t0.Add(5*time.Second), t0.Add(6*time.Second)); !got.Equal(t0.Add(5 * time.Second)) {
		t.Fatalf("first handshake: got %v", got)
	}
	// Routine re-handshakes every 2 minutes keep the timer running.
	for i := 1; i <= 5; i++ {
		hs := t0.Add(time.Duration(i) * 2 * time.Minute)
		if got := l.observe(hs, hs.Add(30*time.Second)); !got.IsZero() {
			t.Fatalf("routine re-handshake %d reset the timer", i)
		}
	}
	// Outage: no handshake for more than 3 minutes (e.g. sleep).
	last := t0.Add(10 * time.Minute)
	if got := l.observe(last, last.Add(4*time.Minute)); !got.IsZero() {
		t.Fatal("an outage itself must not set a connected time")
	}
	back := last.Add(20 * time.Minute)
	if got := l.observe(back, back.Add(2*time.Second)); !got.Equal(back) {
		t.Fatalf("reconnect: got %v, want %v", got, back)
	}
	if got := l.observe(back, back.Add(15*time.Second)); !got.IsZero() {
		t.Fatal("the same handshake must not reset twice")
	}
}
