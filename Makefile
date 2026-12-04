# Build targets for the OLT and ONU agents.

# Go parameters
GOCMD=go
VERSION?=$(shell git describe --tags --always --dirty 2>/dev/null || echo "dev")
COMMIT?=$(shell git rev-parse --short HEAD 2>/dev/null || echo "unknown")
DATE?=$(shell date -u +'%Y-%m-%dT%H:%M:%SZ')
LDFLAGS="-s -w -X wantastic-agent/pkg/version.Version=$(VERSION) -X wantastic-agent/pkg/version.Commit=$(COMMIT) -X wantastic-agent/pkg/version.BuildDate=$(DATE)"
GOBUILD=$(GOCMD) build -ldflags=$(LDFLAGS)
GOTEST=$(GOCMD) test
COMPRESS=upx -9 -v
# Fiber device targets (OLT and ONU)
FIBERAGENT_CMD=./cmd/fiberagent

all: fiberagent-onu fiberagent-olt

clean:
	rm -rf bin

test:
	$(GOTEST) ./cmd/fiberagent ./cmd/wantastic-oltd

# ONU: EcoNet EN7528 MIPS 1004Kc — mipsle softfloat, static, no cgo
# (cgo builds use the cross-toolchain separately for /dev/mem register access)
fiberagent-onu:
	@mkdir -p bin
	CGO_ENABLED=0 GOOS=linux GOARCH=mipsle GOMIPS=softfloat \
		$(GOBUILD) -trimpath -o bin/fiberagent-onu $(FIBERAGENT_CMD)
	$(COMPRESS) bin/fiberagent-onu

# OLT: full agent for proxy deployments (runs on a Linux host managing the OLT)
fiberagent-olt:
	@mkdir -p bin
	CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7 \
		$(GOBUILD) -trimpath -o bin/fiberagent-olt $(FIBERAGENT_CMD)
	$(COMPRESS) bin/fiberagent-olt

# Go core of the macOS packet tunnel extension (docs/embed-core-contract.md
# §2): one universal C archive (arm64 + amd64) and its header in apple/core/.
# Needs the Command Line Tools (clang, lipo); no Xcode.
APPLE_CORE_DIR=apple/core
APPLE_MACOS_MIN=14.0
APPLE_CORE_LDFLAGS="-X wantastic-agent/pkg/version.Version=$(VERSION) -X wantastic-agent/pkg/version.Commit=$(COMMIT) -X wantastic-agent/pkg/version.BuildDate=$(DATE)"
# embedcore_apple leaves out code the App Store app's core never runs (the
# macOS account tools; internal/wusp/platforms/osusers_*.go).
APPLE_CORE_TAGS=embedcore_apple

apple-core:
	@mkdir -p $(APPLE_CORE_DIR)
	@for arch in arm64 amd64; do \
		echo "Building $(APPLE_CORE_DIR)/libwantastic.a for darwin/$$arch"; \
		CGO_ENABLED=1 GOOS=darwin GOARCH=$$arch MACOSX_DEPLOYMENT_TARGET=$(APPLE_MACOS_MIN) \
			CGO_CFLAGS="-O2 -mmacosx-version-min=$(APPLE_MACOS_MIN)" \
			CGO_LDFLAGS="-mmacosx-version-min=$(APPLE_MACOS_MIN)" \
			$(GOCMD) build -buildmode=c-archive -trimpath -tags $(APPLE_CORE_TAGS) -ldflags=$(APPLE_CORE_LDFLAGS) \
			-o $(APPLE_CORE_DIR)/libwantastic-$$arch.a ./internal/libwantastic || exit 1; \
	done
	lipo -create -output $(APPLE_CORE_DIR)/libwantastic.a \
		$(APPLE_CORE_DIR)/libwantastic-arm64.a $(APPLE_CORE_DIR)/libwantastic-amd64.a
	mv $(APPLE_CORE_DIR)/libwantastic-arm64.h $(APPLE_CORE_DIR)/libwantastic.h
	rm -f $(APPLE_CORE_DIR)/libwantastic-arm64.a $(APPLE_CORE_DIR)/libwantastic-amd64.a $(APPLE_CORE_DIR)/libwantastic-amd64.h
	lipo -info $(APPLE_CORE_DIR)/libwantastic.a

# Go core of the iOS packet tunnel extension (apple/ios/README.md): GOOS=ios
# C archives for iphoneos arm64 and the simulator (arm64 + x86_64, lipo'd),
# packaged with the generated header as apple/core/Wantastic.xcframework
# (gitignored). The iOS memory budget (internal/platform/budget/ios.go) and
# wireguard-go's iOS queue sizes come with GOOS=ios; no extra tag is needed.
APPLE_IOS_MIN ?= 17.0
IOS_CORE_BUILD = $(APPLE_CORE_DIR)/ios-build
IOS_XCFRAMEWORK = $(APPLE_CORE_DIR)/Wantastic.xcframework

ios-core:
	@command -v xcodebuild >/dev/null && xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1 || { echo "ios-core needs Xcode with the iOS SDK (xcode-select -s /Applications/Xcode.app)"; exit 1; }
	@rm -rf $(IOS_CORE_BUILD) $(IOS_XCFRAMEWORK)
	@set -e; for slice in iphoneos:arm64:arm64 iphonesimulator:arm64:arm64 iphonesimulator:amd64:x86_64; do \
		sdk=$${slice%%:*}; rest=$${slice#*:}; goarch=$${rest%%:*}; carch=$${rest#*:}; \
		case $$sdk in iphoneos) minflag=-miphoneos-version-min=$(APPLE_IOS_MIN) ;; *) minflag=-mios-simulator-version-min=$(APPLE_IOS_MIN) ;; esac; \
		sysroot=$$(xcrun --sdk $$sdk --show-sdk-path); \
		flags="-isysroot $$sysroot -arch $$carch $$minflag"; \
		out=$(IOS_CORE_BUILD)/$$sdk-$$goarch; mkdir -p $$out; \
		echo "Building $$out/libwantastic.a for ios/$$goarch ($$sdk)"; \
		CGO_ENABLED=1 GOOS=ios GOARCH=$$goarch CC="$$(xcrun --sdk $$sdk -f clang) $$flags" \
			CGO_CFLAGS="-O2 $$flags" CGO_LDFLAGS="$$flags" \
			$(GOCMD) build -buildmode=c-archive -trimpath -tags $(APPLE_CORE_TAGS) -ldflags=$(APPLE_CORE_LDFLAGS) \
			-o $$out/libwantastic.a ./internal/libwantastic; \
	done
	@mkdir -p $(IOS_CORE_BUILD)/iphonesimulator $(IOS_CORE_BUILD)/include
	lipo -create -output $(IOS_CORE_BUILD)/iphonesimulator/libwantastic.a \
		$(IOS_CORE_BUILD)/iphonesimulator-arm64/libwantastic.a $(IOS_CORE_BUILD)/iphonesimulator-amd64/libwantastic.a
	cp $(IOS_CORE_BUILD)/iphoneos-arm64/libwantastic.h $(IOS_CORE_BUILD)/include/libwantastic.h
	xcodebuild -create-xcframework \
		-library $(IOS_CORE_BUILD)/iphoneos-arm64/libwantastic.a -headers $(IOS_CORE_BUILD)/include \
		-library $(IOS_CORE_BUILD)/iphonesimulator/libwantastic.a -headers $(IOS_CORE_BUILD)/include \
		-output $(IOS_XCFRAMEWORK)
	rm -rf $(IOS_CORE_BUILD)
	@for a in $(IOS_XCFRAMEWORK)/*/libwantastic.a; do lipo -info $$a; done
	@plutil -p $(IOS_XCFRAMEWORK)/Info.plist

# Go core of the Android app (docs/embed-core-contract.md §2): one
# libwantastic.so per ABI in the :core module's jniLibs, built with the
# NDK's clang (on macOS its x86_64 host tools run under Rosetta). Linked for
# 16 KB pages, which NDK r27 does not default to, and checked with
# llvm-readelf: every LOAD segment must be aligned to 16 KB or more. The
# embedcore_android tag is for trimming packages out of the core (no package
# uses it yet). The NDK is ANDROID_NDK, else ANDROID_NDK_HOME or
# ANDROID_NDK_ROOT, else the newest r27 (27.*) found in the SDK
# (ANDROID_SDK_ROOT, ANDROID_HOME, then the Android Studio default); on a
# machine with none of these pass ANDROID_NDK=<path>.
ANDROID_NDK_VERSION ?= 27.*
ANDROID_NDK ?= $(firstword $(wildcard $(ANDROID_NDK_HOME) $(ANDROID_NDK_ROOT)) \
	$(lastword $(sort $(wildcard $(ANDROID_SDK_ROOT)/ndk/$(ANDROID_NDK_VERSION)))) \
	$(lastword $(sort $(wildcard $(ANDROID_HOME)/ndk/$(ANDROID_NDK_VERSION)))) \
	$(lastword $(sort $(wildcard $(HOME)/Library/Android/sdk/ndk/$(ANDROID_NDK_VERSION) $(HOME)/Android/Sdk/ndk/$(ANDROID_NDK_VERSION)))))
ANDROID_API ?= 24
ANDROID_NDK_HOST ?= $(shell uname -s | tr '[:upper:]' '[:lower:]')-x86_64
ANDROID_NDK_BIN = $(ANDROID_NDK)/toolchains/llvm/prebuilt/$(ANDROID_NDK_HOST)/bin
ANDROID_CORE_DIR ?= android/core/src/main/jniLibs
ANDROID_ABIS ?= arm64-v8a armeabi-v7a x86_64
ANDROID_CORE_LDFLAGS = -s -w -X wantastic-agent/pkg/version.Version=$(VERSION) -X wantastic-agent/pkg/version.Commit=$(COMMIT) -X wantastic-agent/pkg/version.BuildDate=$(DATE) -extldflags=-Wl,-z,max-page-size=16384

android-core:
	@test -x "$(ANDROID_NDK_BIN)/llvm-readelf" || { echo "No Android NDK r27 found (ANDROID_NDK='$(ANDROID_NDK)'); pass ANDROID_NDK=<path to the NDK>"; exit 1; }
	@set -e; for abi in $(ANDROID_ABIS); do \
		case $$abi in \
		arm64-v8a) goarch=arm64; triple=aarch64-linux-android ;; \
		armeabi-v7a) goarch=arm; triple=armv7a-linux-androideabi ;; \
		x86_64) goarch=amd64; triple=x86_64-linux-android ;; \
		*) echo "unknown Android ABI $$abi"; exit 1 ;; \
		esac; \
		out=$(ANDROID_CORE_DIR)/$$abi/libwantastic.so; \
		echo "Building $$out for android/$$goarch"; \
		mkdir -p $(ANDROID_CORE_DIR)/$$abi; \
		CGO_ENABLED=1 GOOS=android GOARCH=$$goarch GOARM=7 CC=$(ANDROID_NDK_BIN)/$${triple}$(ANDROID_API)-clang \
			$(GOCMD) build -buildmode=c-shared -trimpath -tags embedcore_android -ldflags='$(ANDROID_CORE_LDFLAGS)' \
			-o $$out ./internal/libwantastic; \
		rm -f $(ANDROID_CORE_DIR)/$$abi/libwantastic.h; \
		aligns=$$($(ANDROID_NDK_BIN)/llvm-readelf -lW $$out | awk '$$1 == "LOAD" { print $$NF }'); \
		for a in $$aligns; do \
			case $$a in 0x4000|0x8000|0x10000|0x20000|0x40000) ;; \
			*) echo "$$out: LOAD segment aligned to $$a, need 16 KB (0x4000) or more"; exit 1 ;; \
			esac; \
		done; \
		echo "  $$(wc -c < $$out | tr -d ' ') bytes, LOAD alignment" $$aligns; \
	done

.PHONY: all clean test fiberagent-onu fiberagent-olt apple-core ios-core android-core
