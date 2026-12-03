#!/bin/sh
# Runs the embedded engine's memory soak (internal/embedcore/soak_test.go)
# as a GOOS=ios binary in a booted iOS Simulator. Needs an iOS Simulator
# runtime (xcodebuild -downloadPlatform iOS) and a booted device
# (xcrun simctl boot "iPhone 17"). footprint(1) does not exist in the
# Simulator, so only the Go figures and maxrss are reported.
#
#   apple/ios/sim-soak.sh [peers, default 50,500]
set -eu
cd "$(dirname "$0")/../.."
peers=${1:-50,500}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
arch=$(uname -m)
goarch=$arch; [ "$arch" = x86_64 ] && goarch=amd64
flags="-isysroot $sdk -arch $arch -mios-simulator-version-min=17.0"
CGO_ENABLED=1 GOOS=ios GOARCH=$goarch CC="$(xcrun --sdk iphonesimulator -f clang) $flags" \
	CGO_CFLAGS="$flags" CGO_LDFLAGS="$flags" \
	go test -c -o "$out/embedcore.test" ./internal/embedcore

xcrun simctl list devices booted | grep -q Booted || { echo "boot a simulator first: xcrun simctl boot <device>"; exit 1; }
SIMCTL_CHILD_WANTASTIC_SOAK_PEERS=$peers \
	xcrun simctl spawn booted "$out/embedcore.test" -test.run '^TestMemorySoak$' -test.v -test.timeout 20m
