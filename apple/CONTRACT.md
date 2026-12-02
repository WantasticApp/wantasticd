# Wantastic for macOS: core + Network Extension contract (phase 1)

Branch `apple`, worktree `~/Desktop/kmoz000/wantasticd-apple`. This file is
the single source of truth for the agents building phase 1. Change it only
through the lead.

## Goal of phase 1

The `wantasticd` Go core runs **inside a Mac App Store packet-tunnel app
extension** with the same capabilities it has today (WireGuard to the hub,
P2P punching and the TCP/TLS fallback, WUSP, exit node use and offer, local
access, ping, multiple accounts). The menu-bar tray keeps its current look
and behaviour (ported, not redesigned). The native console comes in phase 2.

## Distribution facts that drive everything

- Mac App Store → sandboxed **app extension** (`.appex`) with
  `com.apple.developer.networking.networkextension = packet-tunnel-provider`
  (not the `-systemextension` variant), App Group
  `group.app.wantastic.mac` (placeholder until the team ID exists),
  sandbox `network.client` + `network.server`. Publisher: Wantastic LLC
  (organization enrollment, required by App Review 5.4).
- In the extension: **no subprocesses, no route/DNS/pf/sysctl writes, no
  launchd, no self-update, no files outside the App Group container.**
- No Xcode on this machine yet. Everything must build and be tested with the
  Command Line Tools: Go with `CGO_ENABLED=1`, Swift with `swift build` /
  `swift test` (Swift Testing, not XCTest). Only the signed bundles wait for
  Xcode.

## Layout

```
apple/
  CONTRACT.md                 this file
  Package.swift               SwiftPM: all Swift modules + tests
  Sources/WantasticKit/       shared: SessionCipher, ConsoleClient (done), models
  Sources/WantasticCoreC/     C target: module map + header for libwantastic.a
  Sources/WantasticTunnel/    PacketTunnelProvider + bridge to the Go core   (agent B)
  Sources/WantasticControl/   app side: provider-message client, TunnelController  (agent C)
  Sources/WantasticTray/      menu-bar tray port (NSStatusItem/NSMenu)          (agent C)
  core/                       built artifacts (libwantastic.a, header); gitignored
internal/applecore/           Go embed API, built as a c-archive              (agent A)
```

Agents touch **only** their own paths. `internal/applecore` may add small,
build-tagged hooks elsewhere in `internal/` (see A.3) but must not edit the
`internal/device/exitnode*.go` / `internal/exitnode/*` files beyond what A.4
says, and never the files that are dirty on `main`.

## A. Go embed API (`internal/applecore`, agent A)

### A.1 Build

```
CGO_ENABLED=1 GOOS=darwin GOARCH=arm64 go build -buildmode=c-archive -trimpath \
  -o apple/core/libwantastic.a ./internal/applecore
```
produces `libwantastic.a` + `libwantastic.h`. A Makefile target `apple-core`
does this (arm64 and amd64, lipo'd into one archive).

### A.2 Exported C functions (exact names)

All strings are UTF-8 NUL-terminated; returned strings are allocated by Go
and freed with `wt_free`. JSON uses snake_case.

```c
// Starts the engine with the account config (the JSON the daemon stores in
// config.conf) on an already open utun fd. stateDir is the App Group
// directory for keys, account index and caches. Returns NULL or an error JSON.
char *wt_start(const char *configJSON, int tunFD, const char *stateDir);
void  wt_stop(void);
// One request/response, same operations as the daemon's localhost API.
char *wt_request(const char *requestJSON);
// Network settings the extension must apply (routes, DNS, MTU, addresses).
// Changes over time (exit node on/off, local access, new tenant routes).
char *wt_network_settings(void);
// Registers a callback the core calls when wt_network_settings changed or
// the tunnel state changed. kind: "settings" | "state".
typedef void (*wt_event_cb)(const char *kind);
void  wt_set_event_callback(wt_event_cb cb);
void  wt_free(char *p);
```

### A.3 Embedded mode

`wt_start` puts the core in embedded mode (a package-level switch the device
reads). In embedded mode the core:
- builds its TUN with `tun.CreateTUNFromFile(os.NewFile(fd, "utun"), mtu)`
  and never creates or names an interface;
- does **not** call `addRoute`, DNS setters, `app_firewall_darwin`, `pfctl`,
  `route`, `networksetup`, `ifconfig`, the updater or launchd helpers;
  instead it records what it would have applied and exposes it through
  `wt_network_settings` (schema A.5) and fires the `settings` event;
- keeps every network feature: WireGuard, P2P, TCP/TLS fallback, WUSP, ping.

### A.4 Exit node and local access on macOS

Kernel NAT is not available in a sandboxed extension. Use the **userspace
forwarder** already built for Windows (`exitnode_userspace.go`,
`exitnode_guard.go`, `exitnode_share_windows.go`, `local_access` via
`exitGuard.setLAN`): flows re-opened from the extension's own sockets, ICMP
echo through **unprivileged** datagram ICMP sockets (no raw sockets). Enable
that path for `darwin && embedded`. Using an exit node = include the default
route in the network settings and exclude the hub/LB endpoint.

### A.5 Network settings JSON

```json
{
  "addresses": ["10.6.85.98/32"],
  "mtu": 1420,
  "included_routes": ["10.6.85.96/27"],
  "excluded_routes": ["172.239.44.171/32"],
  "default_route": false,
  "dns_servers": ["10.6.85.97"],
  "dns_match_domains": [],
  "tunnel_remote_address": "172.239.44.171"
}
```

### A.6 Requests (`wt_request`)

`{"op": "<op>", ...args}` → `{"ok": bool, "error": "...", ...result}`.
Ops mirror `internal/agent/api.go` one to one:

| op | args | result |
|---|---|---|
| `status` | | the daemon's `agent.StatusResponse` JSON |
| `connect`, `disconnect` | | |
| `exitnode.status` | | `ExitNodeResponse` |
| `exitnode.offer` | `enabled` bool | |
| `exitnode.jumpto` | `ip`, `wait_ms` | |
| `exitnode.comeback` | | |
| `localaccess` | `enabled` bool | |
| `ping` | `ip` (optional), `count` | `PingResult` list |
| `accounts`, `accounts.add`, `accounts.use`, `accounts.remove`, `accounts.rename` | as the HTTP handlers | |
| `network.changed` | | (no daemon endpoint: sent by the extension's NWPathMonitor; the core reopens its sockets and re-punches when local candidates changed) |

Reuse the existing handler logic; do not fork it.

### A.7 Gates (agent A)
1. `go test ./internal/applecore/...` passes, including a test that starts
   the engine on a `socketpair`/pipe-backed fake TUN fd in embedded mode and
   gets `status` and `wt_network_settings` back.
2. The c-archive builds for arm64 and amd64.
3. `go test ./...` for the touched packages still passes in normal mode.

## B. Packet tunnel provider (`Sources/WantasticTunnel`, agent B)

- `PacketTunnelProvider: NEPacketTunnelProvider`:
  - `startTunnel`: reads the account config from the App Group (or
    `options`), finds the utun fd (WireGuardKit's method: scan fds for a
    `PF_SYSTEM` control socket whose `UTUN_OPT_IFNAME` starts with `utun`),
    calls `wt_start`, then applies `wt_network_settings` via
    `setTunnelNetworkSettings`.
  - On the `settings` event: re-reads settings and re-applies them.
  - `stopTunnel` → `wt_stop`.
  - `handleAppMessage`: forwards the JSON to `wt_request`, returns the reply.
- A pure function `NetworkSettingsMapper` turns A.5 JSON into
  `NEPacketTunnelNetworkSettings` (IPv4/IPv6, included/excluded routes,
  default route, DNS, MTU). Unit-tested without a running extension.
- Gate: `swift build` and `swift test` pass; mapper tests cover default route
  on/off, excluded hub route, IPv6, DNS match domains.

## C. App side (`Sources/WantasticControl`, `Sources/WantasticTray`, agent C)

- `TunnelController` (`@Observable`, `@MainActor`): loads/creates the
  `NETunnelProviderManager`, starts/stops, sends requests with
  `NETunnelProviderSession.sendProviderMessage`, polls `status` (1 s while
  the menu is open, 3–5 s otherwise), exposes typed state.
- Typed request/response models for every op in A.6 (`Codable`, snake_case),
  shared with the extension through `WantasticKit` if both need them.
- `WantasticTray`: an `NSStatusItem` + `NSMenu` port of the **current** tray
  (`pkg/runner/tray*.go`, `tray_menu_darwin_native.go`, `tray_view.go`,
  `i18n.go`, v1.0.100 layout): same rows, order, switches, icons, wording
  and the 5 languages. Pure view-state derivation (`deriveTrayView`
  equivalent) is unit-tested.
- Gate: `swift build`, `swift test` pass; view-state tests port the cases in
  `pkg/runner/tray_view_test.go` and `tray_exit_menu_test.go`.

## Rules for every agent

- Read the files named above before writing; reuse, don't reinvent.
- Keep disk use low: free space is ~12 GB. `go clean -cache` after Go
  builds; one SwiftPM `.build` only.
- Do not commit, push or tag. The lead integrates and commits.
- Report: what you built, file list, the exact gate commands and their
  output, anything you could not do and why.

## P2P / NAT traversal inside the extension (added 2026-12-02)

A design for near-always-direct P2P is being written at
`ISPApp-TunnelHub/docs/p2p-traversal-design-2026-12.md` (traversal ladder:
IPv6/LAN → PCP/NAT-PMP/UPnP → hole punching → low-TTL priming → port
prediction / block learning → bounded birthday punching → TCP simultaneous
open / QUIC → peer relays → hub relay / TLS fallback). The Go core keeps all
traversal logic; the extension must not prevent any of it:

- Do not wrap, proxy or re-implement the core's UDP sockets in Swift. The Go
  core opens its own sockets inside the extension (sandbox `network.client`
  and `network.server` cover this). No raw sockets: priming uses
  `setsockopt(IP_TTL / IPV6_UNICAST_HOPS)` on normal UDP sockets, which the
  sandbox allows.
- The core needs to bind many UDP sockets for bounded birthday punching;
  don't cap file descriptors below the default, and close nothing it opened.
- Gateway port mapping (PCP / NAT-PMP to the default gateway, UPnP SSDP
  multicast on the LAN) must reach the local network: never add the LAN or
  the gateway to `included_routes`, and keep `excluded_routes` for the hub
  and LB endpoints (A.5). If a future op asks for multicast, it needs the
  `com.apple.developer.networking.multicast` entitlement — note it, don't
  request it yet.
- Path changes (Wi-Fi ↔ Ethernet ↔ cellular): the extension forwards
  `NWPathMonitor` changes to the core as a request op `network.changed`
  (reserved now; the core may ignore it until the P2P plan lands) so the core
  re-gathers candidates and re-punches immediately instead of waiting for a
  timer.
- `wt_request` status JSON keeps the per-peer path (direct / relay / tcp
  fallback) and NAT class fields the core reports, so the tray and console can
  show them.
