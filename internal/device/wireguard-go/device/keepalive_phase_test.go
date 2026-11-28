package device

import (
	"testing"
	"time"
)

func TestPersistentKeepaliveFirstPhase(t *testing.T) {
	const interval = uint32(25)
	const clients = 10_000
	var earliest, latest time.Duration
	for i := 0; i < clients; i++ {
		delay := persistentKeepaliveDelay(interval, false)
		if delay < time.Millisecond || delay > 25*time.Second {
			t.Fatalf("first keepalive delay outside NAT interval: %s", delay)
		}
		if i == 0 || delay < earliest {
			earliest = delay
		}
		if delay > latest {
			latest = delay
		}
	}
	if latest-earliest < 20*time.Second {
		t.Fatalf("cohort phase spread too narrow: %s", latest-earliest)
	}
	if got := persistentKeepaliveDelay(interval, true); got != 25*time.Second {
		t.Fatalf("steady interval = %s", got)
	}
}

func BenchmarkPersistentKeepaliveFirstPhase(b *testing.B) {
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		_ = persistentKeepaliveDelay(25, false)
	}
}
