# Wantastic for iOS

The iOS app runs the same Go core as wantasticd, the macOS app and the
Android app (`internal/embedcore`, C interface `wt_*`,
docs/embed-core-contract.md) inside an `NEPacketTunnelProvider` app
extension. This file covers the iOS architecture, the core build, its memory
budget, what the owner must set up at developer.apple.com, and the phased
plan.

## 1. Architecture

```
Wantastic.app (app.wantastic.ios)                 SwiftUI
  WantasticConsole, WantasticConsoleAPI           native console (being built, shared with macOS)
  WantasticControl                                NETunnelProviderManager, start/stop, provider messages
  WantasticKit                                    models, SessionCipher, ConsoleClient
        |  sendProviderMessage(JSON) -> wt_request
        v
WantasticTunnel.appex (app.wantastic.ios.tunnel)  NEPacketTunnelProvider
  WantasticTunnel (PacketTunnelProvider,          same Swift module as macOS
                   NetworkSettingsMapper)
  WantasticCoreC  (wantastic.h)                   declarations
  Wantastic.xcframework (libwantastic.a)          the Go core, GOOS=ios
        |
App Group group.app.wantastic.ios                 stateDir: config.conf, accounts,
                                                  keys, WUSP caches, wantastic-core.log
```

- **One core, one contract.** The extension calls `wt_start(config, utunFD,
  stateDir)`, applies `wt_network_settings()` with
  `setTunnelNetworkSettings`, forwards app messages to `wt_request`, and
  sends `network.changed` from `NWPathMonitor`. Exactly as on macOS
  (apple/CONTRACT.md §A/§B): a fixed utun fd (found the WireGuardKit way, by
  scanning fds for the `utun` control socket), no protect callback (iOS
  keeps a tunnel provider's own sockets out of its tunnel), no `wt_set_tun`.
- **Shared Swift package.** `apple/Package.swift` already declares
  `.iOS(.v17)`. `WantasticKit`, `WantasticTunnel`, `WantasticControl` and
  the console modules (`WantasticConsoleAPI`, `WantasticConsole`) are meant
  to compile for both platforms; `WantasticTray` (NSStatusItem) is
  macOS-only. The iOS app shell and extension targets are new Xcode targets
  (phase 1 below); they link `apple/core/Wantastic.xcframework` instead of
  `apple/core/libwantastic.a`.
- **App Group container** is the core's `stateDir`. The app reads the log
  and nothing else from it; everything else goes through provider messages.
- **What the extension may not do** (enforced in the core in embedded mode):
  no subprocesses (`TestEmbeddedRunsNoCommands`), no files outside
  `stateDir`, no self-update, no interface/route/DNS changes of its own.

## 2. The core build: `make ios-core`

```
make ios-core      # -> apple/core/Wantastic.xcframework (gitignored)
```

- `CGO_ENABLED=1 GOOS=ios -buildmode=c-archive ./internal/libwantastic`
  for `iphoneos/arm64` and `iphonesimulator/arm64` + `x86_64` (lipo'd),
  minimum iOS 17.0 (`APPLE_IOS_MIN`), stamped with the version like
  `apple-core`. `xcodebuild -create-xcframework` packages the two slices
  (`ios-arm64`, `ios-arm64_x86_64-simulator`) with the generated
  `libwantastic.h`.
- Link the extension with: `Wantastic.xcframework`, `CoreFoundation`,
  `Security`, `libresolv`. Swift sees the functions through the existing
  `WantasticCoreC` module (or the xcframework's header via a bridging
  header). Checked: a Swift executable calling `wt_request` links against
  each slice for `arm64-apple-ios17.0`, `arm64-apple-ios17.0-simulator` and
  `x86_64-apple-ios17.0-simulator` (LC_BUILD_VERSION platform 2 / 7,
  minos 17.0).
- Sizes: device archive 48 MB unstripped; linked into an executable and
  `strip -x`ed, about 20 MB (16 MB `__TEXT`).
- `GOOS=ios` builds the `darwin` files too. Nothing needed build tags: the
  core links no IOKit, no `iwinfo` cgo and no private framework; its imports
  are public libSystem, CoreFoundation and Security symbols. `fork`,
  `execve`, `setuid` appear as imports (Go's `os/exec`/`syscall`) but are
  never called in embedded mode. What did need iOS code:
  - WUSP platform detection fell through to **Linux** on iOS
    (`runtime.GOOS` is `"ios"`): it is now the Apple backend with the
    in-process probe (sysctl, interface ioctls and MIB; no commands), which
    reports `iOS <version>` and the device family from `hw.machine`
    (`desktop_apple_ios.go`).
  - wireguard-go's iOS queue sizes (`queueconstants_iosbudget.go`, upstream
    WireGuardKit's) apply, with a 1700-byte segment size (1668 bytes of
    content). Every frame the core adds to the WireGuard transport is
    bounded below that: WUSP datagrams at 1200 (`WUSPMaxDatagramPayload`,
    checked in `SendWUSPDatagram`), P2P control at 1200
    (`maxP2PControlPayload`); tunnel packets follow the MTU (1380-1420). A
    TCP/TLS fallback frame larger than the buffer would be truncated
    (`tcp_fallback.go` copies into it), so the hub must keep its tunnel MTU
    under 1668 for iOS clients, as it does today.
  - The file is named `_iosbudget`, not `_ios`, so the `wantastic_iosbudget`
    tag can build the iOS sizes into a darwin test binary. That tag is for
    darwin only (on Windows it collides with `queueconstants_windows.go`).
- Go reserves a 32 MB zero-fill array (`crypto/internal/fips140/drbg.memory`,
  `__noptrbss`). It is never touched outside FIPS mode, so it does not count
  in the footprint; watch for it if FIPS mode is ever turned on.

## 3. Memory budget

**Limit.** iOS kills a packet tunnel extension whose `phys_footprint` passes
its limit (jetsam). Apple does not document the number. Apple's forums list
**50 MiB for packet tunnel providers since iOS 15** (15 MiB on iOS 10-14),
with Apple DTS noting the limits change between releases and cannot be
raised; posters report 50 MiB still on iOS 17, 18 and 26, one report of
15 MiB on iOS 17 is contradicted in the same thread:
- https://developer.apple.com/forums/thread/73148?page=2
- https://developer.apple.com/forums/thread/763392
- https://developer.apple.com/forums/thread/106377

So the budget assumes **50 MB** and keeps the Go side near 32 MB, leaving
about 10 MB for Swift, NetworkExtension and dyld data. Measure on a device
(Xcode memory gauge / `os_proc_available_memory()`) before shipping.

**The iOS budget** (`internal/platform/budget/ios.go`, applied by
`embedcore.Start`):

| Field | iOS | daemon / macOS | Android |
|---|---|---|---|
| `memory_limit_mb` (Go soft limit) | 32 | none | 64 |
| `gc_percent` (GOGC) | 50 | 100 | 50 |
| `wireguard_queue` (per-peer and device queues) | 256 | 1024 (const) | 1024 (const) |
| `wireguard_buffers` (per WireGuard pool) | 512 | unbounded (const) | 4096 (const) |
| `wusp_schema_fill` (generated value for every TR-181 parameter) | off | on | on |
| `wusp_background_refresh` (timed re-collection) | off (on demand only) | on | on |
| `speed_test` (daily public speed test) | off | on | on |
| `lan_neighbors` (ARP/NDP cache read) | off | on | on |
| `punch_sockets` (bounded birthday punching) | 32 | 256 | 256 |

`punch_sockets` is a placeholder: no traversal rung opens extra sockets
yet; the one that will must read it.

**Host control: the `budget` request** (no new C export, no hub config
field). It works before `wt_start` and while the core runs:

```
{"op":"budget"}                                        -> {"ok":true,"budget":{...},"default":{...},"in_use":{"wireguard_queue":256,"wireguard_buffers":512,"max_segment_size":1700}}
{"op":"budget","memory_limit_mb":36,"speed_test":false} -> changes only those fields
{"op":"budget","reset":true}                           -> the build's default
```

Go limits apply at once, feature switches at their next run, WireGuard
sizes at the next tunnel start. Out-of-range values are refused
(`memory_limit_mb` 0 or 16+, `gc_percent` -1 or more, `wireguard_queue`
0-4096, `wireguard_buffers` 0-65536, `punch_sockets` 0-1024). Proposed text
for docs/embed-core-contract.md §9 (lead to merge): this block.

**Measurements** (`internal/embedcore/soak_test.go`, macOS 27 on Apple
silicon, 8 Go procs; the engine runs alone in a child process; peers are
direct WireGuard peers that reflect traffic; 30 s of sustained UDP with 256
packets in flight; footprint = `phys_footprint` from footprint(1), what
jetsam counts):

```
WANTASTIC_SOAK_PEERS=0,50,500 go test -run TestMemorySoak -v ./internal/embedcore                           # before
WANTASTIC_SOAK_PEERS=0,50,500 go test -tags wantastic_iosbudget -run TestMemorySoak -v ./internal/embedcore # after (iOS budget)
```

"Before" is this tree with the desktop budget (no tag): the budget package
is present but inert, so it is the behaviour before this change.

| peers | build | footprint peak (idle) MB | Go heap peak MB | Go sys peak MB | GCs / GC CPU | Mbit/s |
|---|---|---|---|---|---|---|
| 0 | before | 180.9 (176.5) | 183.5 | 191.7 | 8 / 3.1% | - |
| 50 | before | 238.5 (179.0) | 294.3 | 306.3 | 9 / 0.0% | 47 |
| 500 | before | 257.5 (203.3) | 294.7 | 308.7 | 9 / 0.0% | 52 |
| 0 | iOS budget | 26.5 (26.4) | 17.7 | 26.2 | 4 / 2.9% | - |
| 50 | iOS budget | 31.4 (27.1) | 21.9 | 30.7 | 10 / 0.0% | 41 |
| 100 | iOS budget | 32.0 (27.9) | 21.5 | 30.9 | 15 / 0.1% | 36 |
| 200 | iOS budget | 33.1 (29.1) | 21.8 | 31.6 | 1960 / 9.4% | 23 |
| 500 | iOS budget | 42.6 (34.5) | 28.6 | 40.8 | 3886 / 15.9% | 37 |
| 200 | iOS, limit 36 | 35.8 (29.9) | 24.6 | 35.3 | 13 / 0.1% | 31 |
| 500 | iOS, limit 40, GOGC 100, queue 64 | 42.4 (35.8) | 27.9 | 40.8 | 233 / 1.3% | 31 |

(Throughput is bounded by the 500 reflecting peers sharing the same Mac;
compare it only within a row group.)

What the numbers say:
- **Before, the core could not run on iOS at all**: 176 MB idle. 75 MB of
  live heap is the WUSP schema fill (`wusp.(*USPAgent).Bootstrap`), the
  rest is its garbage and, under traffic, wireguard-go's 64 KB message
  buffers with unbounded pools.
- **With the iOS budget**: 26 MB idle, 31 MB at 50 direct peers under
  sustained traffic, 32 MB at 100.
- **Per direct peer** about 30 KB (WireGuard peer state, 2 goroutines,
  queues). From about 200 direct peers the Go side reaches the 32 MiB
  limit and the GC works hard (10-16% CPU); 500 direct peers sit at about
  42 MB of Go footprint whatever the limit, which with the Swift side is at
  the 50 MB line. **Phase 2 needs a cap on direct P2P peers on iOS** (idle
  ones fall back to the hub relay); raising `memory_limit_mb` to 36 removes
  the GC churn at 200 peers for 3 MB.
- **Largest fixed cost left**: the WUSP registry and safe-path index
  (`wusp.NewDevice`, `buildSafeParamIndex`, `buildRegistry`): about 12 MB of
  the 18 MB idle heap. Building it lazily (or a trimmed iOS model) is the
  next lever.
- The macOS extension and the Android core (64 MiB limit) still carry the
  75 MB schema fill: they should take `wusp_schema_fill: false` too once
  the console is checked against a model without generated values.

**Simulator.** Xcode 27.2 has the iOS 27.2 Simulator SDK but **no Simulator
runtime** (`xcrun simctl list runtimes` is empty; `xcodebuild
-downloadPlatform iOS` is about 8 GB). The engine's tests, the soak
included, cross-compile for the simulator; `sim-soak.sh` builds them and
runs the soak in a booted simulator once a runtime is installed. A packet
tunnel cannot run in the Simulator; the soak drives the engine directly on
a socketpair, which the Simulator can run.

## 4. Owner: developer.apple.com (team of Wantastic LLC)

1. **App IDs** (Identifiers -> App IDs -> App):
   - `app.wantastic.ios`: capabilities **Network Extensions**, **App Groups**.
   - `app.wantastic.ios.tunnel`: capabilities **Network Extensions**, **App Groups**.
2. **App Group**: `group.app.wantastic.ios`; assign it to both App IDs.
3. **Devices**: register the test iPhone's UDID (connect it, then Xcode ->
   Window -> Devices and Simulators -> Identifier).
4. **Certificates**: an Apple Development certificate (and Apple
   Distribution for TestFlight/App Store) for the team.
5. **Provisioning profiles** (4): iOS App Development for each App ID
   (with the test device), App Store Connect for each App ID. The
   Network Extensions entitlement value is `packet-tunnel-provider`.
6. **App Store Connect**: an app record for `app.wantastic.ios` (name,
   primary language, SKU), the same privacy answers and VPN declaration as
   the Mac app (Wantastic LLC as publisher, App Review 5.4).
7. Optional now, needed later: `com.apple.developer.networking.multicast`
   (only if UPnP/SSDP on the LAN is wanted from the extension; request it,
   it is reviewed by Apple).
8. On the test iPhone: Settings -> Privacy & Security -> **Developer Mode**
   on.

## 5. Phased plan

| Phase | Work | Gate |
|---|---|---|
| 0 (done) | `make ios-core`, iOS WUSP backend, memory budget + `budget` op, soak test | this file's numbers; existing gates green |
| 1 | iOS targets: app shell + `WantasticTunnel.appex` (iOS), entitlements, App Group, link the xcframework; reuse `WantasticTunnel` (utun fd, mapper) and `WantasticControl`; onboarding (claim) and connect/disconnect, account list, exit node, ping. Device logs. | Connects on a real iPhone; `footprint` of the extension under 40 MB idle with 20 peers; `TestEmbeddedRunsNoCommands`-style audit on device logs |
| 2 | Native console (the modules being built now) on iPhone/iPad layouts; WUSP device pages over provider messages; direct-peer cap for iOS (LRU to relay); lazy WUSP registry; on-device memory soak (Instruments, 1 h, 50 peers) | under 45 MB peak on device with 50 peers; no jetsam in 24 h |
| 3 | Background behaviour (on-demand rules, `network.changed` on Wi-Fi/cellular moves, sleep), widgets/Shortcuts, iPad, TestFlight | TestFlight build accepted |
| 4 | App Store submission (privacy, VPN declaration, review notes) | approved |

## 6. Files

- `Makefile` (`ios-core`)
- `internal/platform/budget/` (budget and per-platform defaults)
- `internal/embedcore/budget*.go` (`budget` op, applying the budget), `soak_test.go`
- `internal/device/wireguard-go/device/queueconstants_iosbudget.go`
- `internal/wusp/platforms/desktop_apple_{ios,macos}.go`
- `apple/ios/sim-soak.sh`
