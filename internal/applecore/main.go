// Command applecore is the Go core of Wantastic for macOS, built as a C
// archive (libwantastic.a) and linked into the packet tunnel app extension:
//
//	CGO_ENABLED=1 GOOS=darwin GOARCH=arm64 go build -buildmode=c-archive \
//	  -trimpath -o apple/core/libwantastic.a ./internal/applecore
//
// (make apple-core builds both architectures). The extension hands the core
// its utun fd and an App Group directory; the core runs the same agent as
// wantasticd in embedded mode (no interface, route, DNS, firewall or update
// changes of its own) and reports the network settings the extension must
// apply. The C interface is in exports.go and apple/CONTRACT.md section A.
package main

func main() {}
