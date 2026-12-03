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
internal/embedcore/           Go engine shared with iOS and Android
internal/libwantastic/        the wt_* C shim, built as a c-archive
```

Agents touch **only** their own paths.

## A. Go core

The core's contract is shared with iOS and Android and lives in
**`docs/embed-core-contract.md`**: build (§2), the `wt_*` C interface (§3),
embedded mode (§4), the TUN (§5), socket protection (§6), exit node (§7),
the network settings JSON (§8), requests (§9), events (§10) and the P2P
constraints (§11). The engine is `internal/embedcore`; the C shim is
`internal/libwantastic`, built as `apple/core/libwantastic.a` by
`make apple-core`. What is specific to macOS:

- The extension passes its utun fd to `wt_start` (never -1). The fd stays
  the extension's; `wt_stop` leaves it open. Settings changes are applied
  to the same utun live, so `wt_set_tun` is not used (the core refuses it
  on a fixed fd).
- No protect callback: the system keeps a packet tunnel provider's own
  sockets out of its tunnel. `wt_set_protect_callback` stays unset.
- `network.changed` comes from `NWPathMonitor`; `power.changed` is not sent.
- `WantasticCoreC/include/wantastic.h` declares every export, the
  Android-only ones included; the cabi test compiles against it.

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
- A pure function `NetworkSettingsMapper` turns the settings JSON
  (docs/embed-core-contract.md §8) into `NEPacketTunnelNetworkSettings`
  (IPv4/IPv6, included/excluded routes, default route, DNS, MTU). Unit-tested without a running extension.
- Gate: `swift build` and `swift test` pass; mapper tests cover default route
  on/off, excluded hub route, IPv6, DNS match domains.

## C. App side (`Sources/WantasticControl`, `Sources/WantasticTray`, agent C)

- `TunnelController` (`@Observable`, `@MainActor`): loads/creates the
  `NETunnelProviderManager`, starts/stops, sends requests with
  `NETunnelProviderSession.sendProviderMessage`, polls `status` (1 s while
  the menu is open, 3–5 s otherwise), exposes typed state.
- Typed request/response models for every op of
  docs/embed-core-contract.md §9 (`Codable`, snake_case), shared with the extension through `WantasticKit` if both need them.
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
  and LB endpoints (docs/embed-core-contract.md §8). If a future op asks for multicast, it needs the
  `com.apple.developer.networking.multicast` entitlement — note it, don't
  request it yet.
- Path changes (Wi-Fi ↔ Ethernet ↔ cellular): the extension forwards
  `NWPathMonitor` changes to the core as a request op `network.changed`
  (docs/embed-core-contract.md §9), so the core re-gathers candidates at
  once instead of waiting for a timer, and on a real move reopens its
  sockets and re-punches. Any other update re-checks the IPv6 socket's
  pinned source address and re-pins it if it left the interface (a send
  from a vanished source re-pins too).
- `wt_request` status JSON keeps the per-peer path (direct / relay / tcp
  fallback) and NAT class fields the core reports, so the tray and console can
  show them.
