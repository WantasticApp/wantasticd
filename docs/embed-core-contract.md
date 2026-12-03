# Wantastic Go core: the embed contract (macOS, iOS, Android)

The one contract between the Go core and the apps that host it. The macOS
and iOS packet tunnel extensions and the Android `VpnService` call the same
C functions with the same JSON. Platform specifics live in
`apple/CONTRACT.md` and `android/CONTRACT.md`; where they disagree with this
file, this file wins. Change it only through the lead.

---

## 1. Packages

| Path | What it is |
|---|---|
| `internal/embedcore` | The engine: an importable library with no cgo and no exports. `Start`, `Stop`, `Request`, `SettingsJSON`, `SetEventHook`, `SetTUN`, `SetProtect`. It runs the same agent as `wantasticd`, in embedded mode. |
| `internal/libwantastic` | The only cgo shim (`package main`): the `wt_*` exports (`exports.go`, every platform) and the Android JNI layer (`jni_android.c`, `jni_android.go`). |
| `internal/device/embedded*.go` | Embedded mode in the device: the host's TUN (fixed or swappable), recorded routes, `NetworkSettings`. |
| `internal/platform/sockprotect` | The socket protect hook (section 6). |
| `apple/Sources/WantasticCoreC/include/wantastic.h` | The hand-written C header. It must match the exports exactly; the cabi test compiles against it with `-Werror`. |

## 2. Build

| Target | Output | Notes |
|---|---|---|
| `make apple-core` | `apple/core/libwantastic.a` + `libwantastic.h`, arm64 + amd64 lipo'd | `CGO_ENABLED=1 GOOS=darwin -buildmode=c-archive ./internal/libwantastic`, macOS 14 minimum. iOS is `GOOS=ios` (not wired yet). |
| `make android-core` | `android/core/src/main/jniLibs/<abi>/libwantastic.so` for `arm64-v8a`, `armeabi-v7a`, `x86_64` | `-buildmode=c-shared`, NDK clang `<triple>24-clang` (`ANDROID_NDK`, `ANDROID_API`, `ANDROID_ABIS`, `ANDROID_CORE_DIR` override the defaults). The NDK is `ANDROID_NDK`, else `ANDROID_NDK_HOME`/`ANDROID_NDK_ROOT`, else the newest r27 in `ANDROID_SDK_ROOT`, `ANDROID_HOME` or the Android Studio SDK; the target stops with a message when none is found. Linked with `-Wl,-z,max-page-size=16384`; the target fails unless every `LOAD` segment is aligned to 16 KB or more (`llvm-readelf -lW`). |

Both builds stamp `pkg/version` (Version, Commit, BuildDate), which the
`version` op reports. Their outputs (`apple/core/`,
`android/core/src/main/jniLibs/`) are build products, ignored by git. Sizes on 2 Dec 2026 (stripped): arm64 24.3 MB, armv7
22.8 MB, x86_64 26.1 MB. Nothing is trimmed yet; the `embedcore_android`
build tag is reserved for keeping OLT/ONU, spectral, iwinfo, modem and link
discovery out of the Android core.

## 3. C interface

All strings are UTF-8 and NUL-terminated. Every string the core returns is
allocated by the core and released with `wt_free` (the JNI layer does this
itself). JSON uses snake_case.

```c
typedef void (*wt_event_cb)(const char *kind);
typedef int  (*wt_protect_cb)(int fd);

// Starts the engine with the account configuration (the JSON the daemon
// keeps in config.conf; empty: the one stored in stateDir) on the host's
// open TUN fd, or -1 when the TUN comes later through wt_set_tun. stateDir
// holds keys, accounts, caches and the log. NULL, or {"error": "..."}.
char *wt_start(const char *configJSON, int tunFD, const char *stateDir);
// Stops the engine. A wt_start fd stays open; a wt_set_tun fd is closed.
void  wt_stop(void);
// One request/response (section 9).
char *wt_request(const char *requestJSON);
// The network settings the host applies (section 8).
char *wt_network_settings(void);
// Registers (NULL: removes) the event callback (section 10).
void  wt_set_event_callback(wt_event_cb cb);
// Hands the running core a new TUN fd (section 5). NULL, or {"error": "..."}.
char *wt_set_tun(int tunFD);
// Registers (NULL: removes) the socket protect callback (section 6).
void  wt_set_protect_callback(wt_protect_cb cb);
void  wt_free(char *p);
```

- One engine per process. A second `wt_start` fails with "already running".
- `wt_stop` returns at once, also while an account configuration is still
  loading; a second `wt_stop` is harmless; the core can start again.
- Callbacks run on core threads. `kind` is valid during the call only. A
  callback may call back into the core.

## 4. Embedded mode

`wt_start` switches the device package to embedded mode. In it the core:

- never creates, names or configures an interface, and never runs route,
  DNS, firewall (`pfctl`, iptables), `sysctl`, `networksetup`, `ifconfig`,
  launchd or updater commands. **No subprocesses at all**
  (`TestEmbeddedRunsNoCommands`);
- records the routes it would have installed and reports them, with the
  addresses, MTU and DNS of the account, through `wt_network_settings`;
- writes files only under `stateDir` (`TestEmbeddedWritesOnlyStateDir`):
  `WANTASTIC_STATE_DIR` and `WANTASTIC_CONFIG_DIR` point there;
- keeps every network feature: WireGuard, P2P, the TCP/TLS fallback, WUSP,
  ping, exit node (use and offer), local access, accounts;
- turns updates off (the app store or the app's updater ships the core).

Android caveats while the Android audit (plan task G3) is open: the
Linux-tagged collectors (`exitnode_share_linux.go`, `netctl`, `iwinfo`,
`linkdiscovery`, `wusp/platforms/*_linux.go`, `modem`, `qcaspectral`) also
compile for Android and are not yet proven to stay idle in embedded mode.

## 5. The TUN

**macOS and iOS: one fixed fd.** The extension finds its utun fd and passes
it to `wt_start`. The fd stays the host's: each tunnel start (connect,
account switch) works on a duplicate, and `wt_stop` leaves it open. Changed
settings are applied to the same utun live. `wt_set_tun` is refused on a
fixed fd.

**Android: the TUN comes later and changes.** `VpnService.Builder` takes
addresses, routes, DNS and MTU only at `establish()`, which returns a new
fd each time. So:

1. `wt_start(config, -1, stateDir)`: the engine runs (hub session, P2P) on a
   pending TUN. Packets WireGuard would write are dropped and counted;
   nothing is read.
2. The host reads `wt_network_settings`, calls `establish()`, then
   `wt_set_tun(pfd.detachFd())`.
3. On each later `settings` event whose Builder-relevant content changed,
   the host establishes again and calls `wt_set_tun` with the new fd.

`wt_set_tun` moves the running tunnel to the new fd without a restart:
WireGuard keypairs, P2P sessions and the hub link are kept, only packets in
flight on the old fd are lost. **The core owns every fd given to
`wt_set_tun`**: it closes the previous one after the swap and the current
one at `wt_stop`. On error the fd stays the caller's. On Android a real fd
may also be given to `wt_start`: it stays the host's and can still be
replaced with `wt_set_tun`. The TUN is opened with
`tun.CreateUnmonitoredTUNFromFD` (an app cannot open the netlink socket the
monitored variant needs); packets carry no header and one packet moves per
read and write.

## 6. Socket protection

On Android the VPN captures every socket of the app, the core's own
included, unless each socket is handed to `VpnService.protect()` before it
binds or connects. The core calls the protect hook **synchronously at
socket creation** with the raw fd; a non-zero return (C) or error (Go)
fails that socket. There is no polling.

- Install it before `wt_start`: `wt_set_protect_callback(cb)`, or on
  Android `NativeCore.setHost(host)` (section 12).
- WireGuard's sockets go through it from creation, the rebinds of
  `network.changed` included (`internal/device` adds `sockprotect.Control`
  to wireguard-go's `conn` control functions).
- Installing the first hook also routes `http.DefaultTransport` (so every
  `http.Client` without a Transport of its own, the hub/console API and
  claim requests included) and `net.DefaultResolver` (every `net.Lookup*`
  and the name lookups of `net.Dial`) through protected sockets.
- Name resolution for the core's own names (hub, LB, STUN, console) uses the
  Go resolver against the **underlying network's** DNS servers from
  `network.changed` (`dns_servers`), never the tunnel's resolver: a
  reconnect while the tunnel is down must still resolve the hub.
- Without a hook (the desktop daemon, macOS, iOS) everything is a plain
  pass-through: those systems keep a tunnel provider's own sockets out of
  its tunnel.
- With no DNS servers from the host (none sent yet, an empty
  `dns_servers`, or only entries that do not parse) those names go to
  public resolvers (1.1.1.1, 2606:4700:4700::1111, 8.8.8.8,
  2001:4860:4860::8888; a code constant, not a setting) rather than the Go
  resolver's 127.0.0.1/::1 default: Android has no `resolv.conf`. The next
  non-empty `dns_servers` replaces them.
- Sockets a library opens with no `Control` to hook into (the ICMP sockets
  of `golang.org/x/net/icmp`) are protected right after creation, before
  they send, with `sockprotect.ProtectConn`.
- `Device.DialContext` (WUSP transfers) protects host-network dials; in
  system TUN mode a destination inside the tunnel is dialed unprotected, so
  it enters the VPN and reaches the peer.
- `internal/platform/sockprotect/coverage_test.go` scans the Go files of
  every package the Android core links (`go list -deps` of
  `internal/libwantastic` for android/arm64), this module's and every
  third-party module's, for socket constructors that bypass the hook. A new
  site fails the test until it uses `sockprotect` or is listed with a
  reason. It is a source scan: it sees the constructors named in the test
  (the `net` dial and listen functions, `net.Dialer`/`ListenConfig`/
  `Resolver` literals, `tls.Dial`, `http.Transport` literals, websocket
  dialers, `icmp.ListenPacket`, raw `socket(2)`), not sockets made through
  reflection, assembly or C. What it allows besides converted sites:
  - local and kernel sockets (loopback, unix, netlink, ioctl), which are
    never routed;
  - sites inside the tunnel by design: the netstack's own sockets,
    `Device.DialContext` to tunnel destinations, and the exit-node client's
    internet probe (`probeInternet` in `internal/device/exitnode.go`), which
    must go through the exit node's routes to test them;
  - LAN-only device management that never runs in an app (OLT, MNDP);
  - **third-party sockets that are not protected**, because the library
    opens them itself and takes no dialer from the core:

    | Package | Socket | Reached from |
    |---|---|---|
    | `github.com/showwin/speedtest-go` | its own TCP/UDP dialers and `http.Transport` (latency, packet loss) | `internal/agent/network_speed.go`, which runs on a timer whenever WUSP runs, embedded too |
    | `github.com/huin/goupnp/httpu` | SSDP discovery (`net.ListenPacket`, LAN multicast) | UPnP port mapping (`internal/portmap/upnp.go`) |

    Third-party local sockets (D-Bus, gpsd, ubus, mdlayher netlink) and the
    gorilla websocket fallback dialer (unused: the core always sets
    `NetDialContext`) are listed in the test with their reasons.
  - no first-party internet socket is pending: the TCP/TLS fallback dialer,
    `p2p_client.go` and the Phase 2 STUN sockets (through
    `SetP2PSocketControl`) are protected.

  Before the Android core ships, the two unprotected third-party sites need
  a decision: keep the speed test and UPnP off in the app, or accept that
  their sockets follow the VPN's routes (with an exit node in use, into the
  tunnel).
- **Do not** exclude the app from its own VPN (`addDisallowedApplication`):
  the SSH terminal, port scan, ping and console must reach peers through
  the tunnel. Per-socket protect is what keeps the core's traffic out.

## 7. Exit node and local access

No kernel NAT in an app: the **userspace forwarder** (`exitnode_userspace.go`,
`exitnode_guard.go`) carries an offered exit node and local access, with
unprivileged ICMP datagram sockets (no raw sockets), its flows leaving from
protected sockets. On Android too (which builds as linux), embedded local
access never touches iptables or `/proc` forwarding
(`internal/device/embedded_local_access.go`;
`TestEmbeddedLocalAccessRunsNothing` checks it on every GOOS). Using an exit node sets
`default_route` in the network settings and excludes the hub/LB endpoint.

The exit engine plans the client routes for darwin on every platform (split
default `0.0.0.0/1` + `128.0.0.0/1`, IPv6 reject halves, host bypass routes)
and hands them to the embedded host as intents (`exitnode.RouteSink`:
`AddRoute(prefix, kind)`, `DeleteRoute(prefix)`), never as `/sbin/route` or
`ip route` commands. The host turns them into `default_route`,
`included_routes` and `excluded_routes`.

## 8. Network settings JSON

```json
{
  "addresses": ["10.6.85.98/32"],
  "mtu": 1420,
  "included_routes": ["10.6.85.96/27"],
  "excluded_routes": ["172.239.44.171/32"],
  "default_route": false,
  "dns_servers": ["10.6.85.97"],
  "dns_match_domains": ["wantastic.internal", "85.6.10.in-addr.arpa"],
  "tunnel_remote_address": "172.239.44.171"
}
```

- **DNS on macOS and iOS (split DNS).** Only names of the account's private
  network go to the hub: `dns_servers` keeps only the configured servers
  inside the tenant prefixes (`allowed_ips`; the hub's public fallback such
  as `1.1.1.1` is dropped), and `dns_match_domains` lists `wantastic.internal`
  (every tenant's names end in `<account>.wantastic.internal`) and the
  `in-addr.arpa` zones of the tenant's IPv4 prefixes (a prefix longer than
  /24 gets its /24's zone). The host sets them as `NEDNSSettings.matchDomains`
  with `matchDomainsNoSearch = true` (so they are not added to the search
  list and unqualified lookups are not completed with them), and never uses
  the `[""]` catch-all; all other queries stay on the user's own resolver
  (App Store guideline 5.4). Exception: while an exit node is active the
  tunnel is the default route, Apple ignores `matchDomains`, and all DNS
  goes through the tunnel to the tenant resolver. With no tenant resolver both lists are empty and the host applies no
  DNS settings. Unqualified names (`router`, a peer's bare name) are not
  matched; use the full name. Android is unchanged: the configured servers,
  no match domains.
- **IPv6-only networks (NAT64).** When the hub endpoint is an IPv4 literal
  and the device has no IPv4 route, the embedded core discovers the
  network's NAT64 prefix (RFC 7050: the AAAA records of `ipv4only.arpa`
  through the system resolver) and dials the hub at the synthesized IPv6
  address (RFC 6052); `tunnel_remote_address` and the `/128` in
  `excluded_routes` are then that address. It is recomputed after a network
  move (`network.changed`), and the settings change event fires when it
  changes. The daemon dials the configured endpoint unchanged
  (`internal/device/nat64.go`).

- Lists are never null. Routes are sorted, IPv4 first, deduplicated; a
  route a wider included route already covers (a P2P peer inside the tenant
  prefix) is left out, so a new peer does not change the document.
- `default_route` is true while an exit node carries this device's
  internet traffic. `included_routes` then holds the IPv6 halves (`::/1`,
  `8000::/1`), so IPv6 cannot leak around an IPv4-only exit.
- `excluded_routes` holds `/32` and `/128` host routes (the hub/LB endpoint,
  exit bypass hosts) and, with local access, LAN prefixes. On Android
  protect already keeps the core's own traffic out, so the host applies only
  the prefix exclusions and ignores host routes (they change with every P2P
  attempt and would force an `establish()` each time).
- Gateway port mapping (PCP/NAT-PMP) and SSDP must reach the LAN: the LAN and
  the gateway are never in `included_routes`.

## 9. Requests

`wt_request`: `{"op": "<op>", ...args}` in, `{"ok": bool, "error": "...",
...result}` out. Arguments are JSON values (booleans, numbers, strings);
unknown fields are ignored.

**Local API ops** (need a running core; mirror `internal/agent/api.go` one to
one, the handlers there do the work):

| op | args | result |
|---|---|---|
| `status` | | the daemon's `StatusResponse` (peers with path direct/relay/tcp, NAT class, `hub_last_handshake`) |
| `connect`, `disconnect` | | |
| `exitnode.status` | | `ExitNodeResponse` |
| `exitnode.offer` | `enabled` bool | |
| `exitnode.jumpto` | `ip`, `wait_ms` | |
| `exitnode.comeback` | | |
| `localaccess` | `enabled` bool | |
| `ping` | `ip` (optional), `count`, `interval_ms`, `timeout_ms` | `results` list |
| `accounts`, `accounts.add`, `accounts.use`, `accounts.remove`, `accounts.rename` | as the HTTP handlers (`id`, `name`, `server`) | |

**Core ops** (no daemon endpoint):

| op | args | session | effect |
|---|---|---|---|
| `network.changed` | `reason`, `net_handle` (int64, Android `Network.getNetworkHandle()`), `transport` (`wifi`/`cellular`/`ethernet`/`other`/`none`), `metered`, `dns_servers` [], `has_ipv6` (all optional) | yes | P2P gathers and registers its candidates and clears its retry backoff at once. Only a real move (the candidates on other networks, IPv6 compared by /64, or a new `net_handle`) also reopens the WireGuard sockets (through protect again), returns the hub link to UDP, sends every peer a keepalive, maps the port on the new router and returns direct paths to the relay to punch them again; any other path update costs one Register (and, on macOS, a re-pin of the IPv6 source address if the pinned one left its interface). `net_handle` and `dns_servers` are kept even when the core is not running (the reply is then the "not running" error); a field left out keeps its value; an empty `dns_servers` falls back to public resolvers (section 6). |
| `power.changed` | `screen_on`, `idle` (Doze), `power_save` (all optional) | no | Records the power state (reply echoes it plus `asleep`, which is `idle`: a screen that is only off keeps its keepalives and paths). Waking from more than 60 s of Doze starts a network epoch at once (`"epoch": true`): what `network.changed` does (the sockets reopen only for a move or a new `net_handle`), then, even with nothing moved, a keepalive to every peer with a session, so the hub and direct peers learn NAT mappings that changed during Doze, and a new P2P epoch (not a second one if the network check already started one). Skipped if a `network.changed` ran in the last 2 s or a wake epoch ran in the last 5 minutes. |
| `diagnostics` | none | no | Support data, as JSON: `version`, `commit`, `os`, `arch`, `go`, `running`, `network_changed` (`count`, `last`, `last_reason` of the `network.changed` ops received), `status` (the `status` reply), `p2p` (this device's ID, observed address, candidates, epoch and its reason, NAT class and filter, network-change and stale-path counters, idle-sweep queue, and per peer: state, path `direct`/`relay`, endpoint, observed address, NAT type, punch attempts, last punch result and time, retry time, last handshake; then the client's last 512 control-plane events) and `log` (the core's last 2,000 log lines). No private key: the core logs none, `p2p` holds public keys only, and a log line or status field naming one is withheld. Works while stopped (then `log` only). |
| `version` | | no | `version`, `commit`, `build_date`, `go`, `os`, `arch` |
| `claim.wait` | `server`, `public_key`, `timeout_s` (default 60, max 300), `state_dir` | no | Waits for the console to approve the key (claim websocket), then asks once with a signed request. `{"claimed": false}` until approved, then `{"claimed": true, "claim": {...}}`. Blocks the calling thread. `state_dir` holds the device identity the signature uses when the core is not running. |
| `config.from_claim` | `server`, `private_key`, `public_key`, `claim` (the object, or it as a JSON string) | no | `{"config": {...}}`: the account configuration `wt_start` and `accounts.add` take. |

Every local API op answers "the core is not running" before `wt_start` and
after `wt_stop`. After an account switch where neither account could start,
only `connect` works (it starts the active account again).

Reserved: `device.report` (Android device reading for WUSP), once
`internal/wusp/platforms/desktop_android.go` is ported.

## 10. Events

The callback gets `"settings"` when `wt_network_settings` changed and
`"state"` when the tunnel state did (start, stop, connect, account switch,
exit node). Bursts within 100 ms arrive as one event. A `settings` event
whose document equals the one the host last read is not delivered. Read the
settings after the event, on the host's own thread.

## 11. P2P and NAT traversal

The core keeps all traversal logic (design:
`ISPApp-TunnelHub/docs/p2p-traversal-design-2026-12.md`); the host must not
prevent any of it:

- Do not wrap, proxy or re-implement the core's UDP sockets. The core opens
  its own sockets (sandbox `network.client` and `network.server` on Apple).
  No raw sockets: low-TTL priming uses `IP_TTL` / `IPV6_UNICAST_HOPS` on
  normal UDP sockets.
- Bounded birthday punching binds up to 64 UDP sockets per attempt: don't
  cap file descriptors below the default. On Android each one goes through
  protect (a few microseconds each).
- Send `network.changed` on every path change (NWPathMonitor,
  ConnectivityManager, debounced about 300 ms) and `power.changed` on
  screen, Doze and power-save changes.
- Keep the per-peer path and NAT class fields of `status` visible to the UI.

## 12. Android JNI layer

`libwantastic.so` exports, for `object NativeCore` in package
`app.wantastic.core` (each declared `@JvmStatic external`;
`System.loadLibrary("wantastic")`):

```kotlin
external fun start(config: String, tunFd: Int, stateDir: String): String?  // null or error JSON
external fun stop()
external fun request(json: String): String
external fun networkSettings(): String
external fun setTun(fd: Int): String?                                     // null or error JSON
external fun setHost(host: CoreHost?)                                     // before start
interface CoreHost {
    fun protect(fd: Int): Boolean   // VpnService.protect(fd)
    fun onEvent(kind: String)       // "settings" | "state"
}
```

- Strings cross as real UTF-8 (`String.getBytes("UTF-8")` and
  `String(bytes, "UTF-8")`), not JNI's modified UTF-8, so account names
  with emoji survive. Kotlin never sees `wt_free`.
- `protect` and `onEvent` run on Go threads, attached to the VM as daemons
  once; a thread-specific destructor detaches a thread if it ever exits. Keep them short; `onEvent` may call back into
  `NativeCore`.
- After `protect` returns true, the JNI layer binds the socket to the
  network of the last `network.changed` (`android_setsocknetwork` with
  `net_handle`): `protect()` alone did not keep carrier traffic (Inwi 4G)
  off the VPN. A failed bind is logged; the socket stays protected.
- The core sets a 64 MiB soft memory limit and `GOGC=50` at `start`.
- Start sequence: `startForeground` → `setHost` → `network.changed` →
  `start(config, -1, noBackupFilesDir/core)` → on the first `settings`
  event (or right after start) `networkSettings()` → `establish()` →
  `setTun(pfd.detachFd())`.

## 13. Tests

| Gate | Command |
|---|---|
| Engine, ops, events, no commands, state dir, TUN swap, protect | `go test ./internal/embedcore/...` |
| C interface through `wantastic.h` (c-archive) | `go test ./internal/libwantastic/...` |
| Device embedded mode, swapTUN | `go test ./internal/device/...` |
| Protect hook and socket coverage | `go test ./internal/platform/sockprotect/...` |
| Archives | `make apple-core`, `make android-core` |
| Swift side | `cd apple && swift test` |
