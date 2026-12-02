package main

/*
#include <stdlib.h>

// const char, so the generated libwantastic.h declares the same signatures
// as apple/Sources/WantasticCoreC/include/wantastic.h.
typedef const char wt_cchar;
typedef void (*wt_event_cb)(const char *kind);
typedef int (*wt_protect_cb)(int fd);

// Go cannot call a C function pointer; these do.
static inline void wt_call_event(wt_event_cb cb, const char *kind) {
	if (cb) {
		cb(kind);
	}
}

static inline int wt_call_protect(wt_protect_cb cb, int fd) {
	return cb ? cb(fd) : 0;
}
*/
import "C"

import (
	"encoding/json"
	"fmt"
	"unsafe"

	"wantastic-agent/internal/embedcore"
)

// The C interface of the core (docs/embed-core-contract.md §3). Strings are
// UTF-8 and NUL-terminated; every returned string is allocated here and
// released with wt_free.

// wt_start starts the engine on the host's open TUN fd (-1: the TUN comes
// later through wt_set_tun) with the account configuration JSON (empty: the
// one stored in stateDir). It returns NULL, or {"error": "..."}.
//
//export wt_start
func wt_start(configJSON *C.wt_cchar, tunFD C.int, stateDir *C.wt_cchar) *C.char {
	beforeStart()
	if err := embedcore.Start(goString(configJSON), int(tunFD), goString(stateDir)); err != nil {
		return cJSON(map[string]string{"error": err.Error()})
	}
	return nil
}

// wt_stop stops the engine. A TUN fd given to wt_start stays open; one given
// to wt_set_tun is closed.
//
//export wt_stop
func wt_stop() {
	embedcore.Stop()
}

// wt_request answers one request, the same operations as the daemon's local
// API plus the core's own: {"op": "...", ...} in, {"ok": bool, "error":
// "...", ...} out.
//
//export wt_request
func wt_request(requestJSON *C.wt_cchar) *C.char {
	return cBytes(embedcore.Request([]byte(goString(requestJSON))))
}

// wt_network_settings returns the network settings the host applies
// (docs/embed-core-contract.md §8).
//
//export wt_network_settings
func wt_network_settings() *C.char {
	return cBytes(embedcore.SettingsJSON())
}

// wt_set_event_callback registers (NULL: removes) the function called with
// "settings" when wt_network_settings changed and "state" when the tunnel
// state did. It runs on a core thread; kind is valid during the call only.
//
//export wt_set_event_callback
func wt_set_event_callback(cb C.wt_event_cb) {
	if cb == nil {
		embedcore.SetEventHook(nil)
		return
	}
	embedcore.SetEventHook(func(kind string) {
		ck := C.CString(kind)
		defer C.free(unsafe.Pointer(ck))
		C.wt_call_event(cb, ck)
	})
}

// wt_set_tun hands the running core a new TUN fd, which the core then owns:
// WireGuard moves to it without a restart and the previous fd given here is
// closed. It returns NULL, or {"error": "..."}.
//
//export wt_set_tun
func wt_set_tun(tunFD C.int) *C.char {
	if err := embedcore.SetTUN(int(tunFD)); err != nil {
		return cJSON(map[string]string{"error": err.Error()})
	}
	return nil
}

// wt_set_protect_callback registers (NULL: removes) the function called
// with the fd of every socket the core creates, before it binds or
// connects; non-zero fails that socket. It runs on a core thread.
//
//export wt_set_protect_callback
func wt_set_protect_callback(cb C.wt_protect_cb) {
	if cb == nil {
		embedcore.SetProtect(nil)
		return
	}
	embedcore.SetProtect(func(fd int) error {
		if rc := C.wt_call_protect(cb, C.int(fd)); rc != 0 {
			return fmt.Errorf("the host refused to protect socket %d (%d)", fd, int(rc))
		}
		return nil
	})
}

// wt_free releases a string returned by the core.
//
//export wt_free
func wt_free(p *C.char) {
	C.free(unsafe.Pointer(p))
}

func goString(p *C.wt_cchar) string {
	if p == nil {
		return ""
	}
	return C.GoString((*C.char)(unsafe.Pointer(p)))
}

func cBytes(b []byte) *C.char {
	return (*C.char)(C.CBytes(append(b, 0)))
}

func cJSON(v any) *C.char {
	b, err := json.Marshal(v)
	if err != nil {
		b = []byte(`{"error":"encode"}`)
	}
	return cBytes(b)
}
