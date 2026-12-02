//go:build android

package main

/*
#cgo LDFLAGS: -landroid -llog
#include <stdint.h>

// Defined in jni_android.c: CoreHost.protect(fd), then the socket is bound
// to net_handle (0: left to the system).
extern int wt_android_protect(int fd, int64_t net_handle);
*/
import "C"

import (
	"fmt"
	"runtime/debug"

	"wantastic-agent/internal/embedcore"
	"wantastic-agent/internal/platform/sockprotect"
)

// The Go side of the Android JNI layer (docs/embed-core-contract.md §12);
// the JNI entry points are in jni_android.c.

// Memory budget of the :tunnel process: a soft limit the GC works to keep
// the heap under, and a GC that runs twice as often as the default.
const (
	androidMemoryLimit = 64 << 20
	androidGCPercent   = 50
)

// beforeStart applies the Android memory budget.
func beforeStart() {
	debug.SetMemoryLimit(androidMemoryLimit)
	debug.SetGCPercent(androidGCPercent)
}

// wt_android_set_host installs (on != 0) or removes the protect hook that
// calls up into the Kotlin CoreHost through jni_android.c. Every socket is
// bound to the network of the last network.changed (net_handle): protect()
// alone did not keep carrier traffic off the VPN on some networks.
//
//export wt_android_set_host
func wt_android_set_host(on C.int) {
	if on == 0 {
		embedcore.SetProtect(nil)
		return
	}
	embedcore.SetProtect(func(fd int) error {
		if rc := C.wt_android_protect(C.int(fd), C.int64_t(sockprotect.Network())); rc != 0 {
			return fmt.Errorf("VpnService.protect refused socket %d (%d)", fd, int(rc))
		}
		return nil
	})
}
