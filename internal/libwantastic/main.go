// Command libwantastic is the one cgo shim of the Wantastic apps' Go core
// (internal/embedcore): the wt_* C interface of docs/embed-core-contract.md,
// built as a C archive for macOS and iOS and as a shared library with a JNI
// layer for Android:
//
//	CGO_ENABLED=1 GOOS=darwin GOARCH=arm64 go build -buildmode=c-archive \
//	  -trimpath -o apple/core/libwantastic.a ./internal/libwantastic
//	CGO_ENABLED=1 GOOS=android GOARCH=arm64 CC=<ndk>/aarch64-linux-android24-clang \
//	  go build -buildmode=c-shared -trimpath -o libwantastic.so ./internal/libwantastic
//
// (make apple-core and make android-core build every architecture). The
// host hands the core its TUN fd and a state directory; the core runs the
// same agent as wantasticd in embedded mode (no interface, route, DNS,
// firewall or update changes of its own) and reports the network settings
// the host must apply. The exports are in exports.go; the Android JNI entry
// points in jni_android.c and jni_android.go.
package main

func main() {}
