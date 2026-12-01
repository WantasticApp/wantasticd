# Swift Testing's macro plugin sits in a subfolder the Command Line Tools'
# compiler does not search; point it there.
PLUGINS := /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
SWIFT_TEST_FLAGS := $(if $(wildcard $(PLUGINS)),-Xswiftc -plugin-path -Xswiftc $(PLUGINS))

.PHONY: build test
build:
	swift build
test:
	swift test $(SWIFT_TEST_FLAGS)
