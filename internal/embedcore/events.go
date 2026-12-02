package embedcore

import (
	"bytes"
	"encoding/json"
	"sync"
	"sync/atomic"
	"time"
)

// Event kinds passed to the extension's callback.
const (
	eventSettings = "settings" // wt_network_settings changed
	eventState    = "state"    // the tunnel state changed
)

// eventSettle lets a burst of changes (a tunnel start installs several
// routes, an exit node many bypass routes) reach the extension as one event.
const eventSettle = 100 * time.Millisecond

// eventHub delivers events on its own goroutine, never on the one that
// changed something: the device signals with its locks held, and the
// extension calls back into the core from the callback.
type eventHub struct {
	hook     atomic.Pointer[func(kind string)]
	settings atomic.Bool
	state    atomic.Bool
	kick     chan struct{}
	once     sync.Once

	// snapshot encodes the current network settings; seen is what the host
	// last read through wt_network_settings (nil: nothing since the core
	// started or stopped or the callback changed). A settings event that
	// would show the host what it already applied, such as a P2P peer route
	// inside a tenant prefix, is not delivered.
	snapshot func() []byte
	seenMu   sync.Mutex
	seen     []byte
}

var events = &eventHub{kick: make(chan struct{}, 1), snapshot: settingsJSON}

// settingsJSON is the wt_network_settings document.
func settingsJSON() []byte {
	b, _ := json.Marshal(networkSettings())
	return b
}

// sawSettings records the settings document the host just read.
func (h *eventHub) sawSettings(b []byte) {
	h.seenMu.Lock()
	h.seen = b
	h.seenMu.Unlock()
}

// forgetSettings makes the next settings event be delivered whatever the
// settings are.
func (h *eventHub) forgetSettings() { h.sawSettings(nil) }

// settingsChanged reports whether the settings differ from what the host
// last read.
func (h *eventHub) settingsChanged() bool {
	now := h.snapshot()
	h.seenMu.Lock()
	defer h.seenMu.Unlock()
	return h.seen == nil || !bytes.Equal(now, h.seen)
}

// setHook sets (nil: clears) the function events are delivered to.
func (h *eventHub) setHook(fn func(kind string)) {
	h.forgetSettings()
	if fn == nil {
		h.hook.Store(nil)
		return
	}
	h.hook.Store(&fn)
}

// notify queues an event of kind; repeats before delivery collapse into one.
func (h *eventHub) notify(kind string) {
	switch kind {
	case eventSettings:
		h.settings.Store(true)
	case eventState:
		h.state.Store(true)
	default:
		return
	}
	h.once.Do(func() { go h.run() })
	select {
	case h.kick <- struct{}{}:
	default:
	}
}

func (h *eventHub) run() {
	for range h.kick {
		time.Sleep(eventSettle)
		if h.settings.Swap(false) && h.settingsChanged() {
			h.deliver(eventSettings)
		}
		if h.state.Swap(false) {
			h.deliver(eventState)
		}
	}
}

func (h *eventHub) deliver(kind string) {
	if fn := h.hook.Load(); fn != nil {
		(*fn)(kind)
	}
}
