# Wantastic for Android: rebuild on the shared Go core

Status: plan, 2 Dec 2026. Nothing here is implemented yet. Owner decisions
it follows: **D7** (one Go core for macOS, iOS and Android, from
`ISPApp-TunnelHub/docs/p2p-traversal-design-2026-12.md`), Android becomes a
"super app" (full client and a native console manager), and the app lives in
an `android/` folder on `main` next to `apple/`.

Sources read for this plan: branch `origin/android` (head `c41f955`), the
macOS core in the `wantasticd-apple` worktree (branch `apple`,
`apple/CONTRACT.md`, `internal/applecore`, `internal/device/embedded*.go`),
the removed gomobile engine (`git show 69d92a8^:mobile/`), the portal RPC
allow-list (`ISPApp-TunnelHub/cmd/web/portal/pkg/wsgrpc/tenant_proxy.go`,
`wusp_handler.go`) and the P2P traversal design.

Where this plan makes a choice the owner has not made, it says
**Recommendation**, lists the alternatives, and the owner decides.

---

## 0. Summary

- Keep the Android UI, the account/console client, passkeys, the play/direct
  flavors, updates and the Play compliance work. Replace the Kotlin tunnel
  (`android/tunnel`, `engine/KotlinTunnel.kt`) with the same Go core the
  macOS extension runs.
- The core is exposed with the **same `wt_*` C ABI as macOS**, built as a
  `c-shared` `libwantastic.so` per ABI with a small JNI layer written in
  cgo. No gomobile (section 2.1).
- The Android-specific work is in four places: (1) **TUN fd swap**, because
  Android cannot change a live VPN interface's routes and each change
  needs a new `establish()` and a new fd; (2) **`protect()` on every socket
  the core opens**, done synchronously at socket creation rather than by
  polling; (3) **path changes** sent to the core as `network.changed`;
  (4) the **route recorder**, which today only speaks macOS `/sbin/route`.
- `internal/applecore` is `package main` and cannot be imported. The first
  task moves its logic into an importable `internal/embedcore`. That task
  needs the apple phase 1 merged first (section 3.5).
- The native console comes in phases C0–C10 on top of the existing
  `ConsoleSocket`. The WebView mini app stays as the fallback for anything
  not yet native.

---

## 1. Inventory of the current Android app (`origin/android`)

80 files under `android/`. 37 commits on top of the merge base with `main`.
Package `app.wantastic.android`, minSdk 24, target/compile SDK 36, AGP
8.13.2, Gradle 8.14.3, Kotlin 2.3.21, Compose BOM 2026.05.01.

### 1.1 Modules and features

| Area | Files (under `android/app/src/main/java/app/wantastic/android/` unless noted) | Verdict |
|---|---|---|
| App shell, tabs, VPN consent, notification-permission-in-context | `MainActivity.kt` (365 lines: `requestTunnel`, `requestVpnConsent`, `App`, `Tabs`) | **Keep**. Rewire `startTunnel` to the new engine. |
| UI: Home, Peers, Exit node, Settings | `ui/Screens.kt` (`HomeScreen`, `PeersScreen`, `PeerCard`, `ExitNodeScreen`, `SettingsScreen`), `ui/Glass.kt`, `ui/LiquidGlass.kt`, `ui/Theme.kt` | **Keep**. Data comes from core `status` instead of `KotlinTunnel.stats`. |
| Sign-in, 2FA, registration, reset, captcha | `ui/AuthScreens.kt`, `ui/SignInScreen.kt`, `account/AccountClient.kt` (`signIn`, `sendCode`, `accounts`, `switchTo`, `removeAccount`, `signOut`, `me`, `claimDevice`) | **Keep**. It becomes the base of the native console (section 4). |
| Console channel (X25519 + HKDF-SHA256 + AES-256-GCM over `wss://console.wantastic.app/ws`) | `account/ConsoleSocket.kt` (`call`, `reset`, `seal`, `unseal`, `WebViewCookies`) | **Keep and promote** into its own module `android/consoleclient` (section 5). Add streaming RPCs. |
| Accounts and device setups (per-account WireGuard keys + claim JSON, EncryptedSharedPreferences) | `account/AccountSync.kt`, `account/DeviceSetups.kt`, `claim/ClaimKey.kt`, `claim/ClaimLink.kt` | **Keep, with a migration** to the core's account store (section 2.11). |
| Passkeys (Credential Manager) | `account/Passkeys.kt`; hub origin `android:apk-key-hash:o7Y7…` and `assetlinks.json` (PLAY_STORE.md) | **Keep as is**. |
| Add a device / add by link | `ui/AddDeviceScreen.kt`, `ui/AddByLinkScreen.kt` | **Keep**. |
| Console mini app (WebView, theme sync) | `ui/ConsoleMiniApp.kt` (`ConsoleWebHolder`, `ConsoleMiniApp`) | **Keep as the fallback** for console pages that are not native yet. |
| SSH terminal to peers (JSch + ConnectBot termlib) | `tools/SshSession.kt`, `ui/TerminalScreen.kt` | **Keep**. It runs through the tunnel because the app is not excluded from its own VPN (section 2.4). |
| Port scan | `tools/PortScan.kt` | **Keep** (local, through the tunnel). |
| Updates: direct (bsdiff patches, `update.json`), play (In-App Updates) | `update/Updates.kt`, `src/direct/.../StoreUpdates.kt`, `BsPatch.kt`, `src/play/.../StoreUpdates.kt`, `tools/release_update.py` | **Keep**. Make patches and `update.json` per ABI (section 2.10). |
| Flavors `play` / `direct`, `SELF_UPDATE` BuildConfig, `REQUEST_INSTALL_PACKAGES` only in `src/direct` | `app/build.gradle.kts`, `src/direct/AndroidManifest.xml` | **Keep**. |
| Play compliance: target API 36, `systemExempted` FGS, `SUPPORTS_ALWAYS_ON`, no analytics, backups off, licenses screen | `AndroidManifest.xml`, `ui/LicensesScreen.kt`, `PLAY_STORE.md` | **Keep**. The licenses screen must list the Go core's modules again (the removed `mobile/cmd/golicenses` did this). |
| VPN service, QS tile, notification | `vpn/WantasticVpnService.kt`, `vpn/ConnectTile.kt`, `vpn/ConnectionNotification.kt` | **Rewrite the service**. It moves to the `:core` module and the `:tunnel` process (section 2.3). Keep the tile and notification. |
| Engine abstraction | `engine/Engine.kt` (`Engine`, `EngineStatus`, `Peer`, `ExitCandidate`, `TunnelState`) | **Keep the interface**. Replace its implementation. |
| Kotlin engine glue | `engine/AppEngine.kt`, `engine/KotlinTunnel.kt` | **Replace** with `engine/CoreEngine.kt` (section 2). |
| Device reading for WUSP | `engine/DeviceReport.kt` (`read(context)` → JSON) | **Keep, and move it to `:core`**, because the tunnel service sends it with no UI. It goes to the core as op `device.report` (section 2.9). |
| Kotlin tunnel engine | `android/tunnel/` (`Noise.kt`, `Crypto.kt`, `Device.kt` 682 lines, `P2p.kt` 461, `TunnelConfig.kt`, `ClaimClient.kt`, tests) | **Delete** from main. Its history stays on `origin/android`. Its `build.gradle.kts` reads `SharedSecret` out of `internal/auth/auth.go` into a BuildConfig field, and that goes away with it. |
| Settings (always-on, battery optimisation) | `settings/AppSettings.kt` | **Keep**. Drop the Kotlin-engine toggle. |
| Tests | `account/DeviceSetupLabelTest.kt`, `OnboardingKeyTest.kt`, `claim/ClaimLinkTest.kt`, `testDirect/.../BsPatchTest.kt`; `tunnel/src/test/*` | **Keep** the app tests. Delete the tunnel tests with the module. |
| CI | `.github/workflows/android.yml` (on the `android` branch only) | **Rewrite** for main (section 6.3). |

### 1.2 Go-side Android glue on the `android` branch: superseded, do not merge

The `android` branch changed 20 files outside `android/`
(`git diff $(git merge-base origin/main origin/android) origin/android -- . ':!android'`):
`internal/device/tun_external*.go` (`ExternalTUN`, `ExternalDefaultRoute`,
`TUNRequest`), `Agent.SocketFDs()` in `internal/agent/api.go`, and
`ExternalTUN` branches in `internal/device/device.go` and `exitnode.go`.

This is a second "embedded mode" that competes with the apple branch's
`device.EnableEmbedded` + route recorder + `Device.NetworkSettings()`.
**Do not merge it.** Carry over only:

- `internal/wusp/platforms/desktop_android.go` (the app hands over a device
  reading via `SetAndroidSnapshot`; apps cannot read `/proc`, netlink or
  nl80211). Port it as is.
- The lesson in `tun_external_linux.go`: use
  `tun.CreateUnmonitoredTUNFromFD(fd)`. An app cannot open the netlink route
  socket that the monitored variant listens on. `embedded_darwin.go` uses
  `CreateTUNFromFile`, so the Android TUN opener must be different
  (section 3.2).
- The lesson in commit `00a44f2`: on Inwi 4G, `protect()` alone was not
  enough. Each socket must also be **bound to the underlying network**.
- Check `internal/auth/persistence.go` (+28 lines on the branch) against
  main. Port it only if main lacks it.

### 1.3 History worth knowing

- `69d92a8` removed the gomobile engine (`mobile/`). The APK went from 36 MB
  to 12 MB. Size is a real constraint (section 2.10).
- The old gomobile engine (`git show 69d92a8^:mobile/engine.go`) protected
  sockets by **polling** `SocketFDs()` every 2 s from
  `GoEngine.protectSockets()`. A poller misses every short-lived socket:
  P2P punch pools, the TCP/TLS fallback, STUN, PCP/NAT-PMP, DNS and the
  exit forwarder's flows. Section 2.4 replaces it.
- The same engine turned an exit-node change into **a full engine restart**
  (`GoEngine.defaultRoute`), because the routes had to change. Section 2.5
  replaces that with an fd swap.

---

## 2. Core integration design

### 2.1 Binding: c-shared + JNI in cgo (recommended) vs gomobile bind

| | **c-shared + JNI written in cgo** (recommended) | gomobile bind |
|---|---|---|
| ABI | The same `wt_*` C functions as macOS/iOS (one contract, one set of cabi tests). | A separate Java API that gomobile generates. A second contract to keep in step. |
| Callbacks Go→Kotlin (protect, events) | Hand-written: cache `JavaVM*` in `JNI_OnLoad`, `AttachCurrentThreadAsDaemon` on Go threads, global refs to the callback object and method IDs. About 150 lines of C in the cgo preamble. | Free: a Go interface implemented in Kotlin. |
| Toolchain | Go + NDK clang only (`CC=$NDK/.../aarch64-linux-android24-clang`). No CMake, no extra module. | `golang.org/x/mobile` (not installed here). It needed its own `go.mod` last time (`mobile/go.mod`) and its own AAR. |
| Build flags (16 KB, strip, trimpath) | Fully under our control in one `go build` line. | Passed through gomobile. This worked, but there is one more layer. |
| Output | `jniLibs/<abi>/libwantastic.so` in the `:core` module. | `wantastic-engine.aar` with `libgojni.so`. |

**Recommendation: c-shared + JNI in cgo.** The deciding factor is that the
macOS/iOS host and Android then call the *identical* `wt_start /
wt_request / wt_network_settings / wt_set_event_callback / wt_free`
functions. Everything in `internal/applecore/cabi_test.go` covers both. The
cost is one hand-written callback path (JNI thread attach), which is a
well-known pattern.

The JNI entry points go in a **plain C file inside the shim package**,
`internal/libwantastic/jni_android.c`. The `_android.c` suffix is a build
constraint, and `go build -buildmode=c-shared` compiles it with no CMake.
They cannot go in a cgo preamble: a Go file with `//export` may only
*declare* things in its preamble, and `JNIEXPORT` functions are non-static
definitions. The C file includes `<jni.h>` and `_cgo_export.h` and calls
the `wt_*` exports. It also defines the upcall `int wt_android_protect(int fd)`,
which `jni_android.go` (`//go:build android`) declares `extern` in its
preamble, so Go calls it without a function pointer. This is the
wireguard-android `jni.c` pattern, kept inside the Go package. The C file
defines:

```c
JNIEXPORT jint JNI_OnLoad(JavaVM *vm, void *reserved);           // cache vm, class refs
// app.wantastic.core.NativeCore (Kotlin object with `external fun`s)
JNIEXPORT jstring Java_app_wantastic_core_NativeCore_start(JNIEnv*, jclass, jstring cfg, jint tunFd, jstring stateDir);
JNIEXPORT void    Java_app_wantastic_core_NativeCore_stop(JNIEnv*, jclass);
JNIEXPORT jstring Java_app_wantastic_core_NativeCore_request(JNIEnv*, jclass, jstring json);
JNIEXPORT jstring Java_app_wantastic_core_NativeCore_networkSettings(JNIEnv*, jclass);
JNIEXPORT jstring Java_app_wantastic_core_NativeCore_setTun(JNIEnv*, jclass, jint fd);
JNIEXPORT void    Java_app_wantastic_core_NativeCore_setHost(JNIEnv*, jclass, jobject host); // CoreHost: protect(fd), onEvent(kind)
```

Each one calls the matching Go function directly; there is no second
copy of the logic. Strings cross as UTF-8 (`GetStringUTFChars` /
`NewStringUTF`). Returned Go strings are freed inside the JNI function, so
Kotlin never sees `wt_free`.

Alternative, if the owner prefers gomobile: an `internal/embedcore/mobile`
facade with `type Host interface { Protect(fd int) bool; OnEvent(kind string) }`.
Everything else in this plan stays the same.

### 2.2 Exported API: shared ABI plus two Android additions

The shared ABI (macOS contract A.2) is unchanged. These are added for all
platforms (Apple may ignore them):

```c
// Replaces the TUN the core reads and writes, without restarting WireGuard.
// The core takes ownership of fd and closes the previous one after the swap.
// NULL or {"error": "..."}.
char *wt_set_tun(int tunFD);
// Socket protection hook: called synchronously for every socket the core
// creates, before bind/connect. Returns 0 to allow, non-zero to fail the socket.
typedef int (*wt_protect_cb)(int fd);
void wt_set_protect_callback(wt_protect_cb cb);
```

`wt_start(config, -1, stateDir)` becomes legal and means "TUN comes later via
`wt_set_tun`". On macOS the fd is always ≥ 0 and nothing changes.

New `wt_request` ops (all platforms; add them to `opSpec`/`ops` in the
shared `requests.go` with dedicated handlers, not as local-API routes):

| op | args | effect |
|---|---|---|
| `network.changed` | `reason`, `net_handle` (int64, `Network.getNetworkHandle()`), `transport` (`wifi`/`cellular`/`ethernet`/`other`/`none`), `metered`, `dns_servers` [], `has_ipv6` | Starts a new network epoch (P2P design §2.0). Re-binds the UDP sockets (`device.BindUpdate()` reopens them, so they pass through protect again), updates the core's resolver servers, triggers P2P re-gather and re-punch. Reserved in CONTRACT.md but **missing from `requests.go` today**. |
| `power.changed` | `screen_on`, `idle` (Doze), `power_save` | Lowers P2P pre-warm and poll rates while idle. A wake after more than 60 s counts as an epoch change. |
| `device.report` | `reading` (the `DeviceReport.read()` JSON) | `platforms.SetAndroidSnapshot`, for WUSP. |
| `claim.wait` | `server`, `public_key`, `timeout_s` | `auth.WaitClaimConfig` then `FetchClaimConfig`, as the old `mobile.WaitClaim`. **Sessionless**: works without a running engine. |
| `config.from_claim` | `server`, `private_key`, `public_key`, `claim` | `config.LoadFromClaimConfig` → config JSON. Sessionless. |
| `version` | | Core version and build info. Sessionless. |

`request()` today rejects everything when no session runs. Split the ops
into `sessionOps` and `sessionlessOps`.

### 2.3 Process model and VpnService

**Recommendation:** the core and `TunnelService : VpnService` run in a separate
process (`android:process=":tunnel"`). The UI talks to it through a bound
service. This mirrors the macOS app/extension split
(`sendProviderMessage` ↔ `handleAppMessage`). It also keeps the Go runtime
(which cannot be unloaded) out of the UI process, and the tunnel survives
a UI crash. Always-on VPN starts the service with no UI at all.
Alternative: a single process (as today). It is simpler and has no IPC, but
the Go heap counts against the UI process and a UI crash takes the tunnel
down.

```
android/core/src/main/java/app/wantastic/core/
  NativeCore.kt          external funs (2.1); System.loadLibrary("wantastic")
  CoreHost.kt            protect(fd), onEvent(kind) — called from Go threads
  TunnelService.kt       VpnService; owns NativeCore; foregroundServiceType=systemExempted
  InterfaceBuilder.kt    NetworkSettings → VpnService.Builder → establish()
  NetworkSettings.kt     data class mirroring device.NetworkSettings (A.5)
  NetworkSettingsMapper.kt  pure: settings + API level → BuilderSpec (unit-tested)
  RouteMath.kt           pure: prefix complement for excluded routes below API 33
  NetworkMonitor.kt      ConnectivityManager callbacks → network.changed
  PowerMonitor.kt        screen/Doze/power-save broadcasts → power.changed
  CoreBridge.aidl        request(json): String; registerListener(ICoreListener)
  CoreClient.kt          UI-side: binds, typed requests, StateFlow<CoreStatus>
```

Start sequence in `TunnelService.onStartCommand(ACTION_CONNECT or
"android.net.VpnService" from always-on)`:

1. `startForeground(...)` at once (Android 12+ FGS start rules).
2. `NativeCore.setHost(host)` (protect and event callbacks).
3. `NativeCore.start(configJson or "", -1, noBackupFilesDir/core)`. The core
   starts WireGuard on protected sockets with a pending TUN. Its settings
   are already known from the config (addresses, MTU, server AllowedIPs, DNS).
4. On the first `settings` event (or right after `start` returns): read
   `networkSettings()` → `InterfaceBuilder.establish(spec)` →
   `pfd.detachFd()` → `NativeCore.setTun(fd)`.
5. On every later `settings` event, if `BuilderSpec` changed, run step 4
   again (an fd swap; 2.5). If only something outside the Builder changed,
   do nothing.

`onRevoke()` → `stop()`, then `stopSelf()`. `onDestroy()` → `stop()`. The
`underlying networks` are set with `setUnderlyingNetworks(arrayOf(active))`
on each path change, so the system's metered and transport flags are right.

### 2.4 `protect()` for every socket the core opens

**Design: one synchronous hook at socket creation.** No polling.

- New package `internal/platform/sockprotect`:
  ```go
  // SetHook installs (nil: removes) the function called with the raw fd of
  // every socket the core creates, before bind/connect.
  func SetHook(fn func(fd int) error)
  func Control(network, address string, c syscall.RawConn) error // calls the hook
  func Dialer(d net.Dialer) *net.Dialer          // chains Control
  func ListenConfig() *net.ListenConfig
  func Transport() *http.Transport                // DialContext via Dialer
  func Resolver() *net.Resolver                   // PreferGo, Dial via Dialer, servers from network.changed
  ```
  When no hook is set (desktop daemon, macOS) these are plain pass-throughs,
  so desktop behaviour does not change.
- Wire it into wireguard-go's existing list: add
  `conn.AddControlFn(fn controlFn)` in
  `internal/device/wireguard-go/conn/controlfns.go`. `listenConfig()`
  already runs `controlFns` before bind, so StdNetBind sockets are covered
  from creation. That includes every rebind after `BindUpdate`.
- Call sites to convert (from a grep of `net.Dial*/ListenUDP/ListenPacket/
  Dialer{}/ListenConfig{}/http.Client{}/unix.Socket` in packages linked into
  the core): `internal/device/tcp_fallback.go`, `exitnode.go` (`:1118`
  dialer), `exitnode_userspace.go` (`:107` dialer, which already has
  `Control: exitIPv6SocketControl()`, so chain the two),
  `exitnode_userspace_icmp_unix.go` (unprivileged ICMP datagram sockets:
  protect the fd from `unix.Socket` directly), `link_mtu.go`, `device.go`,
  `wireguard-go/device/p2p_client.go`, `wireguard-go/conn/stun_probe.go`,
  `internal/portmap/natpmp.go`, `gateway.go`, `internal/auth/auth.go` (hub
  HTTP and claim websocket), `internal/agent/usp.go`, `network_speed.go`,
  `internal/platform/dns/dns.go`, `internal/update/update.go` (unused on
  Android, but convert it for completeness).
- Kotlin side, `CoreHost.protect(fd: Int): Boolean`:
  `service.protect(fd)`. Then bind it to the current underlying network
  (the Inwi finding). **Preferred:** do the bind natively in the JNI shim
  with the NDK's public `android_setsocknetwork(net_handle, fd)`
  (`<android/multinetwork.h>`, API 23+), using the `net_handle` from the
  last `network.changed`. That avoids the `ParcelFileDescriptor.fromFd` dup
  the old `GoEngine.protectSockets` needed. Fallback:
  `network.bindSocket(ParcelFileDescriptor.fromFd(fd).fileDescriptor)` in
  Kotlin.
- Cost: one JNI upcall per socket, a few microseconds. Bounded birthday
  punching opens at most 64 sockets per attempt (P2P design Rung 7), which
  is fine. The upcall runs on a Go thread, so the JNI layer uses
  `AttachCurrentThreadAsDaemon` and never detaches.
- **Do not** `addDisallowedApplication(own package)`. The SSH terminal, port
  scan, ping and console mini app must reach peer VPN IPs through the
  tunnel. Per-socket protect is what keeps the core's own traffic out.
- **DNS for the core itself.** Resolving the hub/LB hostname must not go
  through the tunnel's DNS (tenant resolver at `10.x.x.97`). Use
  `sockprotect.Resolver()` (`PreferGo`, protected dial) with the underlying
  network's DNS servers from `network.changed`
  (`LinkProperties.dnsServers`). Set it as the core's resolver for the hub
  endpoint and for `auth`. Without this, a reconnect while the tunnel is
  down can never resolve the hub.
- **Lint gate:** `internal/platform/sockprotect/coverage_test.go` scans the
  packages the shim links (`go list -deps`) for raw socket constructors
  that do not use `sockprotect`. It keeps an explicit allowlist (for
  example, linux-only collectors that never run in embedded mode). A new
  call site fails the test.

### 2.5 TUN fd swap: Android's main difference from macOS

On macOS the utun fd is fixed and the extension re-applies settings to it
live. On Android, `VpnService.Builder` takes addresses, routes and DNS **at
`establish()`**, and a live interface's routes cannot be changed. An exit
node turning on (default route), a new tenant route, local access or an MTU
change all need a new `establish()`, which returns **a new fd**. The system
then tears down the old interface.

**Go: `swapTUN`** (new, `internal/device/embedded_swaptun.go`, build tag
`android` or all, since it is harmless on darwin):

- It implements `tun.Device`. It holds `atomic.Pointer[tunGen]{dev tun.Device; gen uint64}`.
- `Read`: reads from the current generation. When a read fails and the
  generation has changed (the old fd was closed by a swap), it retries on
  the new one. With no generation yet (pending TUN after `wt_start(..., -1)`),
  it blocks until the first `Swap`.
- `Write`: writes to the current generation. If no generation exists yet,
  it drops the packet and counts it.
- `Swap(fd)`: `tun.CreateUnmonitoredTUNFromFD(fd)` → store the new
  generation → close the old device. That close unblocks the old `Read`.
- `Events()`: one `EventUp` at construction. MTU comes from the settings.
- Effect: WireGuard keypairs, P2P sessions and the hub session are
  untouched. Only packets in flight on the old fd are lost.

`device.SetEmbeddedTUN(fd int) error` is the device entry point that
`wt_set_tun` calls.

**Fallback** (if swapTUN shows problems on devices): restart the engine on
the new fd, as `GoEngine.defaultRoute` did. **Recommendation: swapTUN**,
because a restart re-handshakes the hub and every P2P peer on each exit
toggle. Keep the restart path behind an internal flag for the first test
builds.

**Kotlin:** `InterfaceBuilder` calls `establish()` only when
`BuilderSpec` (addresses, routes, DNS, MTU, default route) actually
changed. The core's `eventHub` already coalesces bursts within 100 ms and
suppresses settings the host has already seen (`events.go`).

The mapper splits `excluded_routes` into two kinds. Host routes (`/32`,
`/128`) for the hub, the LB and P2P peer candidates are **ignored**:
protect already keeps the core's own traffic out, and these change with
every P2P attempt, so applying them would mean an `establish()` each time.
**Prefix** exclusions (LAN prefixes, so the local network stays reachable
while an exit node is in use) **are applied** (2.6). This split keeps
re-establish rare.

### 2.6 Routes and DNS: `wt_network_settings` → `VpnService.Builder`

`NetworkSettingsMapper.map(settings, sdkInt): BuilderSpec` (pure, JVM-tested):

| A.5 field | Builder |
|---|---|
| `addresses` | `addAddress(ip, prefix)` for each one (v4 and v6) |
| `mtu` | `setMtu` |
| `included_routes` | `addRoute` for each one |
| `default_route: true` | `addRoute("0.0.0.0", 0)` and `addRoute("::", 0)`, **even with no v6 address**. IPv6 then goes into the tunnel and is dropped, so it cannot leak around the exit node. Never call `allowFamily` in this mode. |
| `default_route: false` | For each family that has no address or route in the tunnel, call `allowFamily(AF_INET6 / AF_INET)`. Without it, Android blocks that family for every app while the VPN is up (Builder docs: a family with no address, route or DNS is blocked; `allowFamily` lets it bypass). A v4-only tenant would otherwise cut the phone's IPv6. |
| `excluded_routes` | Prefix exclusions only (host routes are ignored, see 2.5). API 33+: `excludeRoute(IpPrefix)`. API 24–32: `RouteMath.complement(included ∪ default, excluded)`, a set of prefixes added with `addRoute`. Unit-test it. |
| `dns_servers` | `addDnsServer` |
| `dns_match_domains` | `addSearchDomain` (Android has no split-DNS match list; document the difference) |
| `tunnel_remote_address` | not used (protect covers it) |
| (always) | `setBlocking(false)`, `setUnderlyingNetworks`, `setMetered(false)` on API 29+ (so the VPN does not mark every network metered), `setConfigureIntent(MainActivity)`, `setSession("Wantastic")` |

Local network while an exit node is in use: keep the LAN reachable with
`excludeRoute` (33+) or the complement (older). Gateway port mapping
(PCP/NAT-PMP) and SSDP must never be routed into the tunnel. The same rule
is in CONTRACT.md "P2P inside the extension". UPnP SSDP multicast also
needs `WifiManager.MulticastLock` and the `CHANGE_WIFI_MULTICAST_STATE`
permission. Add it when the core's UPnP rung ships (P2P Phase 4).

### 2.7 Path changes

`NetworkMonitor` registers `ConnectivityManager.registerDefaultNetworkCallback`
(API 24+). It handles `onAvailable`, `onLost`, `onCapabilitiesChanged`
(transport, metered, validated) and `onLinkPropertiesChanged` (DNS, v6).
Changes are debounced by 300 ms and sent as `network.changed`
with `net_handle`. Every protect after that binds to the new network. The
core re-binds its long-lived sockets (`BindUpdate`) on that op. The old
code did this by hand by clearing its `protected` set. The VPN's own
network is ignored (`NET_CAPABILITY_NOT_VPN`).

### 2.8 Always-on VPN, lockdown, Doze and battery

- Always-on: the manifest already declares `SUPPORTS_ALWAYS_ON`. The
  service must start the core from the stored config in `stateDir` with no
  UI. With no claimed account, it posts a "Sign in to connect" notification
  and calls `stopSelf()`.
- Lockdown ("Block connections without VPN"): the core's sockets are
  protected, so they still reach the hub before the tunnel is up. Test it
  on a device (6.2).
- Doze: the FGS type `systemExempted` stays. No wakelocks. `power.changed`
  lets the core skip P2P pre-warming and stretch its 60 s poll while idle.
  On wake, a new epoch makes it re-punch at once rather than waiting for a
  timer. Battery-optimisation exemption stays a user choice: the Settings
  row opens the system page. Do not add the
  `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` permission without checking the
  Play policy.
- Keepalives: the hub keepalive stays at the core's setting. Measure
  handshake recovery after `adb shell dumpsys deviceidle force-idle` and
  `unforce` (device test).

### 2.9 WUSP on Android

`DeviceReport.read()` (already written) → op `device.report` on start and
then once a minute from the service (the old engine did this every 30 polls)
→ `platforms.SetAndroidSnapshot` (port of `desktop_android.go`). Collectors
in `_linux.go` files also compile for `GOOS=android` (the `android` GOOS
satisfies the `linux` build tag). Each of them must be a no-op in embedded
mode on Android: `exitnode_share_linux.go` (iptables), `netctl/netlink_linux.go`,
`iwinfo/vendor_linux.go`, `linkdiscovery/listeners_linux.go`,
`wusp/platforms/firewall_native_linux.go`, `neighbors_linux.go`,
`gps_modemmanager_linux.go`, `clock_sync_linux.go`, `modem`, `qcaspectral`.
Task G3 audits these with a test.

### 2.10 Memory, page size, ABIs and size

- **Memory.** In the Android shim's `start`: `debug.SetMemoryLimit(64 << 20)`
  (soft) and `GOGC=50`. wireguard-go's `queueconstants_android.go` already
  shrinks the queues. `PreallocatedBuffersPerPool = 4096` × 64 KiB caps the
  message pool at 256 MiB worst case, so lower it to 1024 for Android, then
  measure. Any per-peer or per-flow cache in the core must be bounded (the
  hub OOM came from an unbounded ACL flow cache). Gate: PSS of `:tunnel`
  under 80 MB idle and under 120 MB at 50 peers plus exit-node use
  (`dumpsys meminfo app.wantastic.android:tunnel`).
- **16 KB pages.** NDK r27c does not default to 16 KB. Link with
  `-ldflags="-s -w -extldflags=-Wl,-z,max-page-size=16384"`. Gates:
  `llvm-readelf -lW libwantastic.so` shows every `LOAD` aligned `0x4000` or
  more, and `zipalign -c -P 16 -v 4 <apk>` (build-tools 37 has `-P`) passes.
- **ABIs.** `arm64-v8a` (`GOARCH=arm64`, `aarch64-linux-android24-clang`),
  `armeabi-v7a` (`GOARCH=arm GOARM=7`, `armv7a-linux-androideabi24-clang`;
  `android/arm` needs cgo/external linking, which c-shared already uses),
  `x86_64` (`GOARCH=amd64`, `x86_64-linux-android24-clang`; emulator and
  ChromeOS). The direct build's current `abiFilters` lists only the two ARM
  ABIs. Add x86_64 back for ChromeOS and emulators only if the size budget
  allows.
- **Size.** Measured today: `GOOS=android GOARCH=arm64 go build -trimpath
  -ldflags='-s -w' ./cmd/wantasticd` is **24.4 MB** (7.8 MB gzip). Three
  ABIs in one universal APK would undo the 36 → 12 MB win. So:
  - Play: AAB. Play delivers one ABI per device.
  - Direct: **per-ABI APKs** (`splits { abi { isEnable = true; isUniversalApk = false } }`),
    `update.json` and bsdiff patches per ABI (`tools/release_update.py`).
    Use `packaging.jniLibs.useLegacyPackaging = true` for direct (the .so
    is compressed in the APK and extracted at install, so the download is
    smaller). Play keeps the default (uncompressed, Play compresses it).
  - Trim the core for Android with build tags that keep OLT/ONU
    (`internal/oltd`, `wusp/fiberolt`, `fiberonu`), `qcaspectral`,
    `iwinfo`, `modem` and `linkdiscovery` out of the shim. Target under 18 MB
    stripped for arm64. Measure with `go tool nm -size -sort size`.

### 2.11 Keys, accounts and migration from the Kotlin build

- Same package (`app.wantastic.android`) and same signing key, so the new
  build installs over the Kotlin build.
- The Kotlin build keeps per-account setups (X25519 private key + claim
  JSON) in `DeviceSetups` (EncryptedSharedPreferences, Keystore). The core
  keeps `config.conf` and its accounts store in `stateDir`.
- **Owner decision K1, where keys live:**
  (a) the core's files in `noBackupFilesDir/core` (app-private, file-based
  encryption, excluded from backups by `data_extraction_rules.xml`). This
  is simplest and matches every other platform.
  (b) Keystore-wrapped: the app decrypts and passes `configJSON` to
  `wt_start`, and the core never writes the private key to disk. This needs
  a core option to keep the config in memory only.
  Recommendation: (a), with `stateDir` under `noBackupFilesDir`.
- One-time migration on first launch of the new build
  (`app/.../engine/SetupMigration.kt`): for each `DeviceSetups.Setup` with a
  claim, call `config.from_claim` and then `accounts.add`. Mark the
  migration done. Keep `DeviceSetups` read-only for one release, so a
  rollback still works.

---

## 3. Generalizing the shared core (macOS, iOS, Android)

### 3.1 Packages and naming

| Today (branch `apple`) | Target |
|---|---|
| `internal/applecore` (`package main`, cgo, `//export`; holds `engine.go`, `requests.go`, `events.go`, `exports.go`) | **`internal/embedcore`**: an importable library with no cgo and no exports: `Start(cfgJSON string, tunFD int, stateDir string) error`, `Stop()`, `Request([]byte) []byte`, `SettingsJSON() []byte`, `SetEventHook(func(kind string))`, `SetTUN(fd int) error`, `SetProtect(func(fd int) error)`. `engine.go`, `requests.go` and `events.go` move here unchanged except for the package name. Their tests move with them. |
| — | **`internal/libwantastic`** (`package main`, the only cgo shim): `exports.go` (the `wt_*` C ABI, every platform), `jni_android.c` + `jni_android.go` (Android only, section 2.1), `main.go`. Build modes: `c-archive` for darwin/ios and `c-shared` for android. |
| `internal/applecore/cabi_test.go` | Moves to `internal/libwantastic/cabi_test.go`. It runs on the host. |

Why a single shim rather than `applecore` + `androidcore`: one ABI, one
exports file, and the cabi tests cover every platform. iOS is `GOOS=ios`.
That satisfies the `darwin` build tag, so the darwin embedded code applies
to it.

**Alternative**, with less churn on the apple branch: keep
`internal/applecore` as the darwin/ios shim and add `internal/androidcore`.
Both import `internal/embedcore`. That gives two shims with duplicated
`exports.go`. Recommendation: the single shim, renamed **after** apple
phase 1 merges (3.5).

### 3.2 Device-level embedded mode

| File | Change |
|---|---|
| `internal/device/embedded.go` | Platform-neutral already. Keep it. Doc comment: "darwin, ios and android". |
| `embedded_darwin.go` | Split into `embedded_unix.go` (`//go:build darwin \|\| android`: `EnableEmbedded`, `DisableEmbedded`, fd ownership) and `embedded_tun_darwin.go` (`CreateTUNFromFile`, utun 4-byte header). |
| new `embedded_tun_android.go` | `startEmbeddedTUN` → `swapTUN` over `CreateUnmonitoredTUNFromFD` (2.5). `SetEmbeddedTUN(fd)`. |
| `embedded_other.go` | Tag becomes `!darwin && !android`. |
| `exitHost()` in `embedded.go` | It hard-codes `OS: "darwin"`, and `recordExitCmd` parses `/sbin/route`. **Recommendation:** add a route-intent sink to `internal/exitnode` (`type RouteSink interface { Add(p netip.Prefix, k RouteKind); Delete(p netip.Prefix) }`) that the exit engine uses when `Host.Routes != nil`. The embedded host passes its recorder, and the system hosts keep their commands. Keep `recordExitCmd` until the exit engine no longer emits darwin route commands in embedded mode. Alternative: a second recorder for Linux `ip route` syntax. It is more brittle, so it is not recommended. |
| Exit node on Android | Same as macOS A.4: the userspace forwarder (`exitnode_userspace.go`, `exitnode_guard.go`) with unprivileged ICMP datagram sockets. Android allows ping sockets for apps. Using an exit node = `default_route: true`. Offering one = the forwarder dials with protected sockets. Local access (sharing the phone's LAN) works the same way through the forwarder. The old engine forced `AllowLocalAccess=false`; this design does not need that. |

### 3.3 Contract

Move section A of `apple/CONTRACT.md` to **`docs/embed-core-contract.md`**
(the shared contract: exports, settings JSON, ops, events, the P2P
constraints). `apple/CONTRACT.md` and a new `android/CONTRACT.md` then hold
only platform specifics and point to it. The lead edits contracts; agents
only read them.

### 3.4 Not breaking the macOS work

- Never edit `internal/applecore` or the `apple/` folder while the apple
  agents are working (that worktree has a dirty `internal/` right now).
- Rule: every Go change for Android keeps `go test ./internal/applecore/...
  ./internal/device/...` green on darwin, **including
  `embedded_darwin_test.go` unchanged**. `make apple-core` must still build
  arm64 and amd64.
- The `sockprotect` hook defaults to a no-op, and `swapTUN` is used only
  on android. So the macOS code paths do not change.

### 3.5 Sequencing (hard dependency)

`internal/device/embedded*.go` and `internal/applecore` exist **only on
branch `apple`**. Android Go work cannot start on `main` until apple phase 1
is merged. The order is:

1. The lead merges apple phase 1 into `main`.
2. Task G0 (extraction, 3.1) runs on `main` as one mechanical commit, with
   the Makefile `apple-core` target pointing at `./internal/libwantastic`.
3. The Android Go tasks (G1–G5) branch from there.

The Kotlin-only tasks (A1, A3, A4, A5, C0) do not depend on this and can
start immediately.

---

## 4. Native console plan

### 4.1 Foundation (C0)

- Module `android/consoleclient` (package `app.wantastic.console`):
  `ConsoleSocket.kt` moved from `app/account/` unchanged, plus:
  - `PortalApi.kt`: typed suspend functions, one per allowed RPC
    (`TenantPortalService`, `TenantPeerService`, `TenantNetworkService`,
    `TenantWebSSHService`, `WUSPService`, `WebProxyService`,
    `TenantBillingService`, `TenantRegistrationService`). Names come from
    the allow-list in `ISPApp-TunnelHub/cmd/web/portal/pkg/wsgrpc/tenant_proxy.go`
    and `wusp_handler.go`.
  - Models with `kotlinx.serialization` (snake_case like the portal). They
    replace the hand-written `JSONObject` parsing.
  - **Streaming:** `ConsoleSocket.call` is request/response only. Add
    `stream(service, method, req): Flow<JSONObject>` for
    `StreamTenantTopology` and `StreamPortScanStatus`.
  - A cache: the last good response per call in memory and on disk
    (`cacheDir`), so screens render offline. This is what `AccountSync`
    already does for devices.
  - Crypto test vectors shared with `internal/crypto/session_keys.go`
    (hub), `console/src/shared/lib/crypto.ts` and Swift
    `SessionCipherTests.swift`, so all three clients agree.
- The WebView mini app stays, with deep links (`openConsole(path)`), for
  every page not native yet. Each native phase removes one fallback.

### 4.2 Phases

Each phase is one agent working in `app/src/main/java/app/wantastic/android/console/<phase>/`
plus its own tests.

| Phase | Screens | RPCs (from the allow-list) | Notes |
|---|---|---|---|
| C1 Account and security | Profile, password, 2FA, passkeys, sessions, alert recipients | `GetTenantAccount`, `UpdateTenantProfile`, `ChangePassword`, `GetTwoFASettings`, `SetupTOTP`, `VerifyTOTP`, `DisableTOTP`, `SetTwoFAMethod`, `ListPasskeys`, `BeginPasskeyRegistration`, `FinishPasskeyRegistration`, `RenamePasskey`, `DeletePasskey`, `ListTenantSessions`, `DeleteTenantSession`, `GetAlertRecipients`, `SetAlertRecipients` | **Play blocker: account deletion.** No RPC exists (PLAY_STORE.md), so it needs a hub + portal feature first. Add the "Delete account" row when it exists. |
| C2 Dashboard and devices | Dashboard summary, device list, device detail, rename/notes/remove, enrollment tokens, add device, native WG config QR | `GetTenantDashboardSummary`, `GetTenantDashboard`, `ListTenantPeers`, `GetTenantPeer`, `GetTenantPeerStats`, `UpdateTenantPeer`, `UpdateTenantPeerNotes`, `RemoveTenantPeer`, `BatchUpdateTenantPeers`, `PingTenantPeer`, `SetPeerNotification`, `AddTenantPeer`, `GetTenantPeerConfig`, `CreateEnrollmentToken`, `ListEnrollmentTokens`, `DeleteEnrollmentToken`, `GetTenantFleetUptime` | Device lists are keyed by peer id, never by reported values. The fleet uptime % skips no-data days (known hub widget bug). The existing `PeersScreen` merges in console devices. |
| C3 Exit node and local access | Choose and offer an exit node (this phone), assign exit nodes for other devices, local access toggles | Local core ops `exitnode.*`, `localaccess`; console `AssignExitNode` | The phone's own state comes from the core, other devices' state from the console. |
| C4 Access control | ACL rules, strict ACL setting, groups, links (custom links / tag-mesh), access matrix, pair access, check access | `GetTenantACLRules`, `AddTenantACLRule`, `RemoveTenantACLRule`, `GetTenantACLSettings`, `SetTenantACLSettings`, `ListTenantPeerGroups`, `CreateTenantPeerGroup`, `UpdateTenantPeerGroup`, `DeleteTenantPeerGroup`, `AddTenantPeerToGroup`, `RemoveTenantPeerFromGroup`, `CompileTenantGroups`, `GetTenantCompilationStats`, `ListTenantGroupLinks`, `CreateTenantGroupLink`, `UpdateTenantGroupLink`, `DeleteTenantGroupLink`, `CloneTenantGroupLink`, `ReorderTenantGroupLinks`, `SetTenantGroupLinkEnabled`, `GetTenantAccessMatrix`, `SetTenantPairAccess`, `CheckTenantAccess` | Follow the policy model: device carve-out → custom links → tag-mesh → untagged-mesh. The device↔peer carve-out is never shown as blockable. |
| C5 Topology and links | Topology map, link cards (airOS-style), cellular tower view, locations | `GetTenantTopology`, `StreamTenantTopology`, `SetTenantTopologyLocation`, `GetTenantLinks`, `SetTenantLinkAntenna`, `GetTenantCellularTower` | Map library: choose a licence-compatible one (MapLibre Native, BSD). The basemap must not need a key. |
| C6 WUSP device pages | Device state (overview, interfaces, radios, mesh, cellular, OLT/ONU), snapshots and backups | `WUSPService`: `ListDeviceStates`, `GetDeviceState`, `SyncDeviceState`, `GetSupportedDM`, `SendGet`, `ListSnapshots`, `GetSnapshot`, `CreateSnapshot`; `SendSet`/`SendOperate`/`SendAdd`/`SendDelete` only from explicit user actions with a confirmation | **Passive by default**: no timed scans, spectral captures or vendor SET commands. |
| C7 Remote access | Web SSH, Winbox sessions, web proxy, port scan | `CreateTenantWebSSHSession`, `ListTenantWebSSHSessions`, `DisconnectTenantWebSSHSession`, `List/Create/Update/Delete/DuplicateTenantWinboxSession`, `ClearTenantWinboxCredentials`, `CreateWebProxySession`, `ListWebProxySessions`, `CloseWebProxySession`, `StartPortScan`, `PausePortScan`, `ResumePortScan`, `StopPortScan`, `StreamPortScanStatus`; SSH accounts `List/Get/Create/Update/Duplicate/DeleteTenantSSHAccount` | The local SSH terminal (`SshSession.kt`, through the tunnel) stays. Web SSH is for devices not reachable from the phone. |
| C8 Team and sharing | Access shares, invites, QR, pending shares, API keys, MCP config | `CreateAccessShare`, `ListAccessShares`, `DeleteAccessShare`, `ResendAccessShareInvite`, `GetPendingShares`, `AcceptAccessShare`, `RejectAccessShare`, `LeaveAccessShare`, `GenerateShareQR`, `GetAccessShareByToken`, `SelectShare`, `DeselectShare`, `ListAccessibleAccounts`, `CreateAPIKey`, `ListAPIKeys`, `RevokeAPIKey`, `GetMCPConfig` | |
| C9 Billing and backups | Plan status; backups list/request/restore | `GetSubscriptionStatus`, `GetAvailablePlans`, `GetBillingHistory`, `ListBackups`, `RequestBackup`, `GetBackupDownloadURL`, `RestoreBackup`, `GetRestoreStatus`, `DeleteBackup` | **Play policy:** a Play app cannot sell digital subscriptions outside Play Billing or link out to Stripe checkout. The `play` flavor shows plan status only. Checkout and portal links go in `direct`. Owner decision B1: add Play Billing or not. |
| C10 Ask AI / Copilot | Chat with tool approvals | `OpenCopilotSession`, `SendCopilotMessage`, `DecideCopilotToolCall`, `SubmitCopilotToolResults`, `GetCopilotStatus`, `CloseCopilotSession`, `ListCopilotSessions` | Last phase. |

---

## 5. Repo layout on `main`

```
android/
  README.md  PLAY_STORE.md  CONTRACT.md            (Android specifics; shared part in docs/embed-core-contract.md)
  settings.gradle.kts  build.gradle.kts  gradle.properties  gradle/wrapper/*  gradlew  gradlew.bat
  app/                 UI, flavors play/direct (app.wantastic.android)
  core/                app.wantastic.core: NativeCore, TunnelService, mapper, monitors, AIDL
    src/main/jniLibs/<abi>/libwantastic.so          (built, gitignored)
  consoleclient/       app.wantastic.console: ConsoleSocket, PortalApi, models
  tools/release_update.py
internal/embedcore/    shared engine (from internal/applecore)
internal/libwantastic/ the one cgo shim (c-archive for Apple, c-shared + JNI for Android)
internal/platform/sockprotect/
Makefile               targets apple-core, android-core
.github/workflows/android.yml
docs/embed-core-contract.md
```

`android/tunnel/` is not carried over. `settings.gradle.kts` includes
`:app`, `:core`, `:consoleclient`.

### 5.1 Moving the branch content (the lead does the git)

1. **Clean the local leftovers first.** `android/` in the main checkout
   already holds 980 MB of untracked build output (`android/app/build`,
   `android/tunnel/build`, `.gradle`, `.kotlin`) and a
   `keystore.properties`. They must not be staged. Delete the build
   folders (ask before touching shared caches). Keep the keystore file out
   of git. `android/.gitignore` already lists it, but confirm with
   `git check-ignore`.
2. **Recommendation, path checkout (no merge):** on a branch from `main`
   after apple lands,
   `git checkout origin/android -- android/ .github/workflows/android.yml`,
   then `git rm -r android/tunnel`. Commit with a message that names the
   source commit (`origin/android c41f955`). History stays on the
   `android` branch. A tag such as `android-kotlin-engine-final` on
   `c41f955` keeps it findable.
3. **Do not merge `origin/android`.** It brings the 20 superseded Go files
   (1.2), which conflict with `embedded.go`.
4. Port `internal/wusp/platforms/desktop_android.go` separately (task G3).
5. Alternative: `git subtree`/merge with `-s ours` for the Go side, which
   preserves history in `git log android/`. It is more complex for little
   gain.

---

## 6. Build and test gates

### 6.1 On this Mac (no device)

Toolchain found: Go 1.27.3; JDK 17.0.21 (`/opt/homebrew/opt/openjdk@17`);
SDK `~/android-sdk-radex` with build-tools 36.0.0 and 37.0.0, platforms
`android-35` and `android-37.0`, NDK 27.2.12479018 (r27c, host
`darwin-x86_64`, runs under Rosetta; clang 18.0.3 checked), and
platform-tools (adb). Not present: `cmdline-tools`/`sdkmanager`, gomobile,
emulator images. About 15 GB free.

| Gate | Command | Checked today |
|---|---|---|
| Core cross-compiles for Android | `CGO_ENABLED=0 GOOS=android GOARCH=arm64 go build -o /dev/null ./cmd/wantasticd` and `go vet` of `internal/device`, `internal/agent` in the apple worktree | **Passes** (main and apple) |
| Shared core unit tests (darwin host) | `go test ./internal/embedcore/... ./internal/libwantastic/... ./internal/device/... ./internal/platform/sockprotect/...` | — |
| Android shim builds, 3 ABIs | `make android-core` (below) | — |
| 16 KB alignment | `$NDK/toolchains/llvm/prebuilt/darwin-x86_64/bin/llvm-readelf -lW android/core/src/main/jniLibs/arm64-v8a/libwantastic.so \| grep LOAD` → `Align 0x4000` or more | — |
| Exports present | `llvm-nm -D --defined-only libwantastic.so \| grep -E 'Java_app_wantastic_core_NativeCore_\|JNI_OnLoad\|wt_'` | — |
| Size budget | `ls -l jniLibs/*/libwantastic.so` (arm64 under 18 MB target) | 24.4 MB measured for the full daemon |
| Kotlin unit tests | `cd android && ./gradlew :core:testDebugUnitTest :consoleclient:test :app:testPlayDebugUnitTest :app:testDirectDebugUnitTest` | blocked (6.4) |
| APKs | `./gradlew :app:assemblePlayDebug :app:assembleDirectDebug :app:lintPlayDebug` | blocked (6.4) |
| APK alignment | `~/android-sdk-radex/build-tools/37.0.0/zipalign -c -P 16 -v 4 app/build/outputs/apk/direct/debug/*.apk` | — |
| CI file | `~/go/bin/actionlint .github/workflows/android.yml` | — |
| Clean-up | `go clean -cache` (or a temp `GOCACHE`), remove `android/*/build` after each task | — |

`make android-core` (new Makefile target, next to `apple-core`):

```make
ANDROID_NDK ?= $(HOME)/android-sdk-radex/ndk/27.2.12479018
ANDROID_API ?= 24
NDK_BIN = $(ANDROID_NDK)/toolchains/llvm/prebuilt/darwin-x86_64/bin
ANDROID_CORE_DIR = android/core/src/main/jniLibs
ANDROID_CORE_LDFLAGS = -s -w -extldflags=-Wl,-z,max-page-size=16384
android-core:
	@set -e; for t in arm64:arm64-v8a:aarch64-linux-android arm:armeabi-v7a:armv7a-linux-androideabi amd64:x86_64:x86_64-linux-android; do \
	  goarch=$${t%%:*}; rest=$${t#*:}; abi=$${rest%%:*}; triple=$${rest#*:}; \
	  mkdir -p $(ANDROID_CORE_DIR)/$$abi; \
	  CGO_ENABLED=1 GOOS=android GOARCH=$$goarch GOARM=7 CC=$(NDK_BIN)/$$triple$(ANDROID_API)-clang \
	    $(GOCMD) build -buildmode=c-shared -trimpath -tags embedcore_android -ldflags='$(ANDROID_CORE_LDFLAGS)' \
	    -o $(ANDROID_CORE_DIR)/$$abi/libwantastic.so ./internal/libwantastic; \
	  rm -f $(ANDROID_CORE_DIR)/$$abi/libwantastic.h; \
	done
```

The `:core` Gradle module gets a `buildCore` Exec task wired before
`mergeJniLibFolders`. It is skipped when `-PprebuiltCore=true`, so
UI-only work never needs Go.

### 6.2 Needs a device (physical phone over adb; no emulator images here)

- VPN consent without UI for tests:
  `adb shell appops set app.wantastic.android ACTIVATE_VPN allow`.
- Instrumented tests (`android/core/src/androidTest/`): start
  `TunnelService`, check `establish()`, `setTun`, a swap while pinging a
  peer (loss limited to in-flight packets, no new hub handshake in core
  status), and that `protect` was called for every socket (count via a
  debug op).
- Path change Wi-Fi ↔ cellular: the tunnel recovers in under 5 s, and the
  `network.changed` epoch appears in the core log.
- Carrier NAT (Inwi 4G and others): hub reachable (the bindSocket lesson),
  P2P ladder results by NAT class.
- Always-on plus lockdown, at boot, with no UI opened.
- Doze: `adb shell dumpsys deviceidle force-idle` then `unforce`; handshake
  recovery time.
- Memory: `adb shell dumpsys meminfo app.wantastic.android:tunnel` (2.10
  budget).
- 16 KB: a device with the 16 KB developer option (Pixel 8 and later) or a
  16 KB system image.
- Passkeys (Credential Manager, Play services), Play In-App Updates
  (internal test track), direct self-update with per-ABI patches.
- Install **test builds** on the test phone. Tag `android-v*` releases
  only after the owner confirms.

### 6.3 CI (`.github/workflows/android.yml` on main)

- Triggers: `push` to `main` with paths `android/**`, `internal/**`,
  `Makefile` and the workflow file; tags `android-v*`. Releases are cut
  from `main` instead of the `android` branch. Update `README.md` and
  `PLAY_STORE.md` to match.
- Steps: setup-go (go.mod version), setup-java 17, `nttld/setup-ndk` (or
  `sdkmanager "ndk;27.2.12479018"`), then `make android-core` (Linux host:
  `NDK_BIN` uses `linux-x86_64`, so make it a variable), then
  `./gradlew` tests, lint, `assemble{Play,Direct}Release` and
  `bundlePlayRelease`, then the zipalign and readelf gates, then per-ABI
  `release_update.py`.
- versionCode: keep `GITHUB_RUN_NUMBER + 200`. The run number is per
  workflow file, so it stays monotonic after the move, but check this
  against the last published code.

### 6.4 Toolchain blockers on this Mac

1. **compileSdk/targetSdk 36 needs `platforms/android-36`, which is missing**
   (only 35 and 37.0 are installed). `cmdline-tools`/`sdkmanager` is also
   missing, so it cannot be installed the usual way.
2. **Gradle 8.14.3, AGP 8.13.2 and Kotlin 2.3.21 are not cached.** The
   cache has Gradle 8.11.1 and 9.9.2, AGP 9.4.1 and Kotlin 2.2.x.
   `~/.gradle` is already 7.7 GB.
   Owner options:
   - (a) download them (roughly 1–2 GB with dependencies, out of about
     15 GB free) plus platform 36 (install `cmdline-tools` first, about
     150 MB);
   - (b) move the project to what is cached: compileSdk 37, AGP 9.4.1,
     Gradle 9.9.2. AGP 9 has built-in Kotlin support, so the
     `org.jetbrains.kotlin.android` plugin goes and the build files change.
     targetSdk can stay 36 for Play.
   Neither is done yet.
3. NDK r27c does not default to 16 KB pages, so the flag in 2.10 is
   mandatory. The host binaries are x86_64 (Rosetta works).
4. No emulator system images, and little disk for one (2–4 GB). Use a
   physical phone.
5. gomobile is not installed. The recommended design does not need it.

---

## 7. Task breakdown for parallel agents

Rules for every task: touch only the listed paths. No commit, push or tag;
the lead integrates. Read `docs/embed-core-contract.md` (or apple
CONTRACT.md section A until it moves). Report the files changed, the exact
gate commands and their output, and anything not done. Clean build
leftovers afterwards.

### Wave 0: lead, sequential

| ID | Task | Paths | Acceptance |
|---|---|---|---|
| L0 | Merge apple phase 1 into main. Clean `android/` leftovers. Path-checkout the branch content (5.1). Decide 6.4 option (a) or (b) and K1. Write `docs/embed-core-contract.md` and `android/CONTRACT.md` (every task reads them). Pre-create the shared build lines so no Wave 1 task edits shared Gradle files: `include(":core", ":consoleclient")` in `android/settings.gradle.kts`, and `implementation(project(":core"))` and `implementation(project(":consoleclient"))` in `android/app/build.gradle.kts`, with empty module skeletons. | git; the contract docs; the four build lines | `git status` clean; `android/tunnel` absent; no keystore tracked; `./gradlew projects` lists `:app :core :consoleclient` |
| G0 | Extract `internal/embedcore` from `internal/applecore`. Create the `internal/libwantastic` shim. Point `make apple-core` at it. Move the tests. No behaviour change: `SetTUN` and `SetProtect` exist only as stubs that return "not supported" until G1 and G2 fill them in. | `internal/applecore` (removed), `internal/embedcore/`, `internal/libwantastic/`, `Makefile` (`apple-core` only), `apple/Makefile` if it names the path | `go test ./internal/embedcore/... ./internal/libwantastic/... ./internal/device/...` pass; `make apple-core` builds both archs; `cd apple && swift build && swift test` pass |

### Wave 1: parallel (disjoint paths)

| ID | Task | Paths (exclusive) | Acceptance |
|---|---|---|---|
| G1 | Android embedded TUN: split `embedded_darwin.go` (3.2), `swapTUN`, `device.SetEmbeddedTUN`, exit `RouteSink`. Pending TUN for fd −1: `EnableEmbedded` rejects `tunFD < 0` today, and changing that is part of this task. Once G2's package exists, G1 also chains `sockprotect.Control` into the `exitnode.go:1118` dialer. | `internal/device/embedded*.go`, new `internal/device/embedded_swaptun*.go`, `internal/device/exitnode.go`, `internal/exitnode/` | `embedded_darwin_test.go` unchanged and green. New `embedded_swaptun_test.go`: socketpair-backed fake TUN; swap under traffic, reads continue on the new fd, old fd closed, `Events` sends one `EventUp`, pending-TUN writes are dropped and counted. `GOOS=android GOARCH=arm64 CGO_ENABLED=0 go vet ./internal/device/...` passes. RouteSink test: exit on/off yields the same `NetworkSettings` as the darwin recorder for a fixture. |
| G2 | `sockprotect` and every call site (2.4), resolver | `internal/platform/sockprotect/` (new), `internal/device/wireguard-go/conn/controlfns.go` + `stun_probe.go`, `wireguard-go/device/p2p_client.go`, `internal/device/{tcp_fallback,exitnode_userspace,exitnode_userspace_icmp_unix,link_mtu,device}.go` (not `exitnode.go`, which G1 owns), `internal/portmap/`, `internal/auth/auth.go`, `internal/agent/{usp,network_speed}.go`, `internal/platform/dns/` | `coverage_test.go` green. With a recording hook, an embedded-mode start on the fake TUN records an fd for each bind socket, the hub HTTP and claim dial, STUN and the TCP fallback. With no hook, every existing test still passes. |
| G3 | New ops: `network.changed`, `power.changed`, `device.report`, `claim.wait`, `config.from_claim`, `version`; sessionless ops; port `desktop_android.go`; Android no-op audit of `_linux.go` collectors in embedded mode; `SetMemoryLimit` | `internal/embedcore/requests*.go`, `internal/embedcore/ops_*.go`, new `internal/agent/netchange.go`, `internal/wusp/platforms/desktop_android.go` and any `_linux.go` guard in `internal/wusp/platforms/`, `internal/linkdiscovery`, `internal/netctl` | Op table tests in the style of `ops_test.go`. `network.changed` triggers `BindUpdate` (fake bind counts reopen). Sessionless ops work with no engine running. `GOOS=android go vet` passes. The audit test asserts no `exec`/netlink call is reached in embedded mode on android (a fake runner). |
| G4 | JNI layer and Android build: `jni_android.c` + `jni_android.go` (2.1), the `wt_android_protect` upcall with `android_setsocknetwork`, `wt_set_tun`, `wt_set_protect_callback`; `make android-core`; `embedcore_android` trim tags | `internal/libwantastic/jni_android.{c,go}`, `internal/libwantastic/exports.go` (new exports only), `Makefile` (`android-core` only) | Builds all 3 ABIs with NDK r27c. readelf `LOAD` alignment ≥ 0x4000. `llvm-nm` shows all `Java_app_wantastic_core_NativeCore_*`, `JNI_OnLoad`, `wt_*`. Sizes reported. The cabi tests still pass on darwin. |
| A1 | `:core` Kotlin module: `NativeCore`, `CoreHost`, `TunnelService` (`:tunnel` process), `InterfaceBuilder`, `NetworkSettingsMapper`, `RouteMath`, `NetworkMonitor`, `PowerMonitor`, AIDL bridge, `CoreClient`. **Move `DeviceReport.kt` here** from `app/engine/`: the service sends `device.report` with no UI under always-on, and `:core` cannot depend on `:app`. | `android/core/` (skeleton from L0), `app/.../engine/DeviceReport.kt` (removed) | JVM tests: the mapper for default route on/off, IPv6, excluded routes on API 33 vs the complement on 24–32, DNS/search domains; `RouteMath.complement` property tests; spec diff decides re-establish. `./gradlew :core:testDebugUnitTest :core:assembleDebug` with `-PprebuiltCore=true` and a stub `.so`. |
| A3 | Console client module (C0): move `ConsoleSocket`, `PortalApi` typed calls, models, streaming, cache, shared crypto vectors | `android/consoleclient/` (skeleton from L0); `app/.../account/ConsoleSocket.kt` removed, imports updated in `app/.../account/` | `./gradlew :consoleclient:test`: crypto vectors match the Go/TS/Swift vectors, counters only grow, the stream decoder works on recorded frames, model round-trips match fixtures captured from the portal. |
| A4 | Build and CI: ABI splits for direct, `useLegacyPackaging` per flavor, per-ABI `release_update.py`, new `android.yml` on main, the Gradle choice from L0 | `android/app/build.gradle.kts` (packaging/splits blocks only), `android/build.gradle.kts`, `android/gradle/`, `android/tools/release_update.py`, `.github/workflows/android.yml` | `actionlint` clean. `release_update.py` unit test for per-ABI `update.json`. `./gradlew :app:assembleDirectDebug` gives one APK per ABI. `zipalign -c -P 16` passes. |
| A5 | Licences: regenerate the Go module notices for the core (from `go list -m -json all`) as an asset read by `LicensesScreen` | `android/app/src/main/assets/go-licenses.json`, a `tools/golicenses/` generator, `ui/LicensesScreen.kt` | Every module in `go list -deps ./internal/libwantastic` has an entry. The screen test renders it. |

### Wave 2: integration (after G1–G4 and A1)

| ID | Task | Paths | Acceptance |
|---|---|---|---|
| A2 | Replace the Kotlin engine: `engine/CoreEngine.kt` implements `Engine` over `CoreClient`; delete `AppEngine.kt` and `KotlinTunnel.kt`; `vpn/WantasticVpnService.kt` → delegate to or alias `TunnelService` (manifest keeps the component name for always-on continuity); `DeviceReport` → `device.report`; `SetupMigration.kt` (2.11); claims through `claim.wait` | `android/app/src/main/java/app/wantastic/android/{engine,vpn}/`, `MainActivity.kt` (wiring), `AndroidManifest.xml`, `app/build.gradle.kts` (dependencies) | No reference to `app.wantastic.tunnel`. Unit tests: status JSON → `EngineStatus` mapping (peers, direct/relay/tcp path, NAT class, throughput history); the migration turns 2 fixture setups into 2 accounts. `assemblePlayDebug` and `assembleDirectDebug` succeed. |
| D1 | Device run (lead or owner, with a phone): every item in 6.2 | — | A written results table. Releases only after the owner confirms. |

### Wave 3: native console, one agent per phase, in parallel

C1–C10 from 4.2. Each owns `app/src/main/java/app/wantastic/android/console/<phase>/`
and its tests. It may add methods to `PortalApi` only through a small,
reviewed change to `consoleclient` (to avoid conflicts, the lead merges
these). Acceptance for each phase: view-model unit tests with recorded RPC
fixtures (success, empty, error, offline cache); Compose screenshot or
semantics tests for the main screen; the WebView fallback is removed for
those pages; no write RPC without an explicit user action (C6 passive
rule).

### Dependencies at a glance

```
L0 ─┬─ G0 ─┬─ G1 ─┐
    │      ├─ G2 ─┤
    │      ├─ G3 ─┼─ A2 ── D1
    │      └─ G4 ─┘    ▲
    ├─ A1 ─────────────┘
    ├─ A3 ── C1..C10
    ├─ A4
    └─ A5
```

---

## 8. Owner decisions collected

- **Binding:** c-shared + JNI (recommended) or gomobile (2.1).
- **Process:** a separate `:tunnel` process (recommended) or a single process (2.3).
- **TUN changes:** swapTUN (recommended) or engine restart (2.5).
- **K1, key storage:** core files in `noBackupFilesDir` (recommended) or Keystore-wrapped in-memory config (2.11).
- **Shim naming:** a single `internal/libwantastic` (recommended) or `applecore` + `androidcore` (3.1).
- **Toolchain (6.4):** download AGP 8.13/Gradle 8.14.3/platform 36, or move to AGP 9.4.1/Gradle 9.9.2/compileSdk 37.
- **B1, billing in the play flavor:** status only, or add Play Billing (C9).
- **x86_64** in the direct APKs (ChromeOS), or Play only.
- **Hub feature: account deletion** (a Play blocker for production).
