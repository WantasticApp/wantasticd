# Wantastic for Mac: the main window, device pages and tools

Status: design for the owner and the build lead. No code was changed for this
document. It extends `ios/UI_REDESIGN.md` (the iOS 27 design kit: tokens,
tiles, hero, attention card, icon circles, "Get help") to a native macOS
window, and adds what the iOS app does not have: full device pages (every
web-console device tab, converted to the design kit) and working tools (ping,
traceroute, a native SSH terminal, web page, Winbox, Screen Share, Remote
Desktop). The device pages and tools live in a shared SwiftPM module, and
iOS gets them too (§9).

Items marked **[VERIFY]** are assumptions that must be checked on a real
build or device before they ship. Items marked **[HUB]** need hub (TunnelHub)
work. Items marked **[AGENT]** need wantasticd (Go agent) work. §15 lists the
owner decisions.

---

## 0. Baseline: Tailscale's windowed macOS app

Sources: [Tailscale blog, "Windowed macOS UI beta"](https://tailscale.com/blog/windowed-macos-ui-beta),
[Tailscale blog, March 2026](https://tailscale.com/blog/macos-notch-escape).
The window is on by default from client 1.96.2.

| Tailscale does | What we take | What we add |
|---|---|---|
| Runs **alongside** the menu-bar app, which stays. Quitting asks "quit completely or keep running in the menu bar" | Same model. The tray stays exactly as it is. The window is an extra surface | Closing the window returns the app to menu-bar only, as today (§2.3) |
| Sidebar: a **searchable list of devices** with connection status | A device-first window: Peers and Devices are top-level sidebar items, and search is in the toolbar | A Home dashboard first (the iOS hero + tiles), and Console sections |
| Selecting a device opens a **right-hand detail panel** (IPs, status). Actions: copy MagicDNS name and IPs, **ping**, Taildrop | List + detail split. Copy on every address, Ping in the detail | **Full device pages** (WUSP tabs), SSH terminal, Screen Share, Remote Desktop, web page, Winbox |
| **Exit nodes** in a central searchable panel, with a recommended one and a play button | Exit node picker as a sheet from the Exit tile (iOS §4.3), plus a toolbar menu | Offer this Mac as an exit node, Local access (from the tray) |
| **Errors at the bottom of the sidebar**, a debug window (errors, warnings, bug report, reset), a red dot on the Dock icon | Sidebar status footer with the current error and **Get help**, and a Dock badge for critical errors | Diagnostics in Settings (copy, share, reset), the same as iOS |
| **Mini player**: a compact window with a connect button, an exit selector and an account switcher | Not copied. The tray is our mini player | — |
| Shortcuts: only ⌘Q is documented | — | A full menu and shortcut set (§11) |

Tailscale's window has no SSH terminal, no remote-desktop launchers and no
device-management pages. These are where Wantastic is "more complete".

---

## 1. Principles (iOS §1, adapted to the Mac)

1. **Status first, then the network, then controls.** This is unchanged from
   iOS.
2. **One prominent action per screen.** On a Mac this means one
   `.glassProminent` / `.borderedProminent` button per content pane. Toolbar
   items are never prominent.
3. **Glass only on the navigation layer.** On macOS 26+ that is the
   sidebar, toolbar, sheets and floating controls. Content is opaque. Below
   macOS 26, use system materials (`.sidebar`, `.titlebar`) through
   `wtGlass` (§2.5).
4. **Honest numbers.** "—" means no data, never "0". Handshake wording stays
   *Active/Idle*.
5. **Native Mac components.** Use `NavigationSplitView`, `List(.sidebar)`,
   `Table` where columns help, `.inspector` (macOS 14), `.searchable`
   in the toolbar, `Menu`, `ContentUnavailableView`, `Commands`, window tabs,
   context menus everywhere, and drag-out of addresses as text.
6. **Passive.** Opening a screen reads what the hub already stored. Nothing
   in the app polls a device, scans ports, runs a speed test or starts a
   radio action on a timer. Every active action is a click (memory rule: no
   timed radio actions). The one exception is the remote-access TCP check
   (§8.4), which is bounded.
7. **Nothing is lost.** Every tray and iOS feature has a place (§13).
8. **No purchase UI.** Billing is status text only. Browser hand-offs keep the
   `client=app-mac` marker (`ConsoleLink.marked`).
9. **Every error, blocked or attention state offers Get help**, which opens
   `WTHelp.docsURL` (https://wantastic.app/docs) through `WTGetHelpButton`.

---

## 2. App structure, lifecycle and windows

### 2.1 Hosting

The app stays an AppKit `@main AppDelegate` with `LSUIElement = YES`
(`App/Info.plist`). The tray, the claim flow and the data-declaration window
all depend on that, so it is not converted to a SwiftUI `App`.

- **`MainWindowController`** (new, replaces `ConsoleWindowController`). It is
  an `NSWindowController` whose content is an `NSHostingController` with
  SwiftUI `MainRootView` (a `NavigationSplitView`). It keeps today's
  behaviours: `setActivationPolicy(.regular)` on show, `.accessory` when the
  last main/terminal/device window closes, and frame autosave.
- **Toolbar.** Use SwiftUI `.toolbar` inside the hosted view, with
  `window.toolbarStyle = .unified` and `titlebarAppearsTransparent` off. On
  macOS 26 the system draws the glass toolbar and sidebar.
- **Settings.** A SwiftUI `Settings` scene needs the SwiftUI `App`
  lifecycle, which this app does not use. Instead, a `SettingsWindowController`
  hosts `SettingsView` (a `TabView` with `.tabViewStyle(.automatic)`, which
  renders as the macOS preferences toolbar). It is opened by the app menu
  "Settings…" item (⌘,). That gives the same look and the same shortcut
  **[VERIFY toolbar-tab look under NSHostingController on 14 and 26]**.
  This departs from the brief's "Settings scene", so it is owner decision
  **M12**. The alternative is moving to a SwiftUI `App` with
  `@NSApplicationDelegateAdaptor(AppDelegate.self)` and a real `Settings`
  scene. On macOS 14, though, the tray's `NSMenu` cannot open that scene
  without the private `showSettingsWindow:` selector (`openSettings` is
  SwiftUI-environment only), and a SwiftUI `Window` scene opens at launch
  unless suppressed (`defaultLaunchBehavior(.suppressed)` is macOS 15+)
  **[VERIFY]**.
- **Menu bar.** Today's `mainMenu()` in `ConsoleWindowController` moves to a
  `MainMenuBuilder` that `MainWindowController`, the device windows and the
  terminal windows share. It is installed while any app window is open
  (§11).
- **Both flavours.** App Store (Network Extension) and Direct (system
  extension, `#if WANTASTIC_DIRECT`) use the same window code. Only launch
  detection differs (§2.3).

### 2.2 Data declaration first (App Review 5.4)

This is unchanged. Until `DataDeclaration.isAccepted()`, the only window is
the declaration. There is no tray, no main window, and no console or tunnel
request. After **Continue**, the main window opens (first run) and the tray
starts.

### 2.3 Launch, reopen, close, quit

| Event | Behaviour |
|---|---|
| Launched by the user (Finder, /Applications, Dock, Spotlight, Launchpad) | Tray starts, **and the main window opens on Home** |
| Launched as a **login item** (Direct flavour registers `SMAppService.mainApp`; App Store users may add it) | Tray only, no window. Detect it with the launch Apple event's `keyAELaunchedAsLogInItem` (`NSAppleEventManager.shared().currentAppleEvent`, `.paramDescriptor(forKeyword: keyAEPropData)`) **[VERIFY under SMAppService on 14 and 26]**. If it cannot be told apart, open the window (it is harmless) |
| Opened again while running (double-click in Finder, Dock click, `open -a Wantastic`) | `applicationShouldHandleReopen` opens or fronts the main window. Today it only reopens an existing console. It must always open the window |
| Tray **Open Wantastic** (⌘O inside the tray menu) | Same as reopen |
| Close the main window (⌘W, red button) | The window closes and the session's console connection is torn down (today's `teardown()`). If no device or terminal windows remain, `setActivationPolicy(.accessory)`: the Dock icon goes and the tray stays. The tunnel is unaffected |
| Close with open terminal sessions | Terminal windows are independent and stay open, and the Dock icon stays until they close. Closing a connected terminal asks first (§7.3) |
| ⌘Q (app menu) or tray **Quit** | As today, Quit stops the tunnel, then quits. With connected SSH sessions it first asks "Quit Wantastic? 2 terminal sessions will be closed and the VPN disconnected." **Owner decision M6**: also offer Tailscale's "Keep running in the menu bar" button in that alert |
| Dock badge (M14) | A red badge dot appears only while the window is open and attention card #1/#2/#4 applies (§4.1). The Dock icon does not exist while hidden |

### 2.4 Multi-window rules

| Window | Count | Identity | Restores at relaunch |
|---|---|---|---|
| Main window | **One** (⌘N does not make more; ⌘0 shows it) | `"main"` | Frame and sidebar selection (`@SceneStorage` equivalent: `UserDefaults` key `main.selection`). Never restored on a login-item launch |
| Device window ("Open in New Window" on a device) | One per device. A second open fronts it | `"device-<peerID>"` | No (it needs a console session) |
| Terminal window | Any number. Native window tabs: `tabbingIdentifier = "app.wantastic.terminal"`. ⌘T adds a tab to the same device, and ⌘N (in a terminal) opens a new window to the same device | `"term-<uuid>"` | No (it needs credentials and a live session) |
| Settings | One | `"settings"` | Frame only |
| Data declaration (review mode from Settings/tray) | One, sheet-like panel | — | No |

All windows share one `ConsoleSession` (the native encrypted console
channel). It is opened by the first window that needs it and torn down when
the last such window closes. This changes today's "one window owns the
session" rule. The session object moves from `ConsoleWindowController` to
`AppDelegate` (`ConsoleSessionHost`, reference-counted by windows).

### 2.5 Platform tiers

| macOS | Look |
|---|---|
| 26+ | Liquid Glass sidebar and toolbar (system). `glassEffect`, `GlassEffectContainer`, `.glass`/`.glassProminent` button styles, `ToolbarSpacer`, `backgroundExtensionEffect` on the Home hero. Checked in the MacOSX27.2.sdk swiftinterfaces: `glassEffect`, `GlassEffectContainer` and `glassProminent` are `@available(macOS 26.0)`; `inspector(isPresented:)` is `@available(macOS 14.0)` |
| 14–25 | `wtGlass` falls back to `.regularMaterial` + hairline (already in `DesignTokens.swift`), with `.borderedProminent`/`.bordered` + `.buttonBorderShape(.capsule)`. The sidebar uses the system `.sidebar` material |
| Reduce Transparency | `surfaceRaised` + hairline (existing `wtGlass` rule) |

`DesignTokens.swift` already resolves colours through
`NSColor(name:dynamicProvider:)` on macOS, so no token work is needed for the
Mac beyond the new Mac sizes in §10.

---

## 3. The main window

### 3.1 Size

| | Value | Why |
|---|---|---|
| Default | **1180 × 760** pt, centred on first open | Fits a 13" MacBook Air (1470×956 effective) with the Dock |
| Minimum | **880 × 580** pt | Sidebar 200 + list 300 + detail 380. Below this, the list/detail split collapses the sidebar first (`columnVisibility = .doubleColumn`) |
| Sidebar | min 200, ideal 230, max 280 | System Settings range |
| List column (Devices) | min 280, ideal 320, max 420 | Two-line rows at 13 pt |
| Peers table | min 420 | Columns hide right to left when narrow (§4.2) |
| Detail | min 380 | Device pages scroll vertically and their tile grids reflow (4 → 2 columns below 620 pt) |
| Inspector (Peers) | 280–360 | Peer detail beside the Peers table (§4.2) |
| Full screen | Supported, `.fullScreenPrimary` | |

### 3.2 Layout

```
┌──────────────────────────────────────────────────────────────────────────────────────────┐
│ ● ● ●  [◧]  [● Personal ⌄]            Home            [⌕ Peers and devices ] [VPN ⬤] [⋯] │  unified toolbar (glass on 26)
├───────────────┬──────────────────────────────────────────────────────────────────────────┤
│ ⌂ Home        │                                                                          │
│ ⇄ Peers    9  │   content (Home: single scrolling column, max readable width 880,        │
│ ▭ Devices  8  │   centred; list screens: list column + detail column)                    │
│               │                                                                          │
│ CONSOLE       │                                                                          │
│ ◎ Overview    │                                                                          │
│ ● Account     │                                                                          │
│ ▭ Billing     │                                                                          │
│               │                                                                          │
│ WEB CONSOLE   │                                                                          │
│ ⋮ Topology  ↗ │                                                                          │
│ ↗ Exit nodes ↗│                                                                          │
│ ⌂ Local acc. ↗│                                                                          │
│ ✓ Access    ↗ │                                                                          │
│               │                                                                          │
│───────────────│                                                                          │
│ ● Connected   │  ← sidebar status footer: state, and the current error + Get help        │
│ ⚙ Settings    │                                                                          │
└───────────────┴──────────────────────────────────────────────────────────────────────────┘
```

### 3.3 Sidebar items

> **Update 2026-12-05 (owner feedback).** No Billing item: Account shows the
> plan, device usage and one button (Upgrade / Manage subscription) that
> opens the web billing page unmarked (web checkout everywhere). Topology,
> Exit nodes, Local access and Access control are native pages in a
> **Network** group (no browser links): Exit nodes and Local access act on
> this Mac's tunnel; Topology reads `GetTenantTopology`; Access control
> reads `GetTenantACLSettings`, `ListTenantGroupLinks`,
> `ListTenantPeerGroups`, switches rules with `SetTenantGroupLinkEnabled`
> and tests with `CheckTenantAccess`. The sidebar is at least 220 pt; the
> window's minimum width is sidebar + 850 pt, the widest pane minimum.

This reconciles the owner's list (Home, Peers, Console: Overview, Devices,
Account, Billing status, Settings) with Tailscale's device-first layout.
**Devices moves up next to Peers**, and Console keeps the account-level pages.
**Owner decision M1** covers the alternative of keeping Devices under
Console, exactly as the owner's list wrote it.

| Group | Item | SF Symbol | Icon circle tint (`WTTint`) | Badge (trailing count) | Needs |
|---|---|---|---|---|---|
| — | **Home** | `house.fill` | `accent` | — | — |
| — | **Peers** | `point.3.connected.trianglepath.dotted` | `direct` | Peer count while connected | Tunnel |
| — | **Devices** | `laptopcomputer.and.iphone` | `devices` | "6/8" online/total when signed in | Console sign-in (signed out: sign-in card) |
| Console | **Overview** | `gauge.with.dots.needle.33percent` | `accent` | — | Console |
| Console | **Account** | `person.crop.circle` | `relay` | — | Console |
| Console | **Billing** | `creditcard` | `exitOff` | Plan word ("Standard"), status only | Console |
| Web console (header footnote "Opens in your browser") | Topology, Exit nodes, Local access, Access control | `point.3.filled.connected.trianglepath.dotted`, `arrow.up.forward.circle`, `house`, `checkmark.shield` + trailing `arrow.up.forward.app` | `exitOff` | — | Browser |
| Footer | **Status** row | State dot (shape + colour: filled/ring/half) + "Connected" / "Not connected" / "No internet" | — | — | — |
| Footer | **Settings** | `gearshape` | — | — | Opens the Settings window (⌘,), not a pane. **M2** |

- The sidebar uses `List(selection:)` with `.listStyle(.sidebar)`. Icons are
  20 pt icon circles (`WTIconCircle` at Mac size, §10), as in System Settings.
- Signed out of the console, the Console items stay visible. Each shows the
  sign-in card in the detail (iOS §6.3, Mac form width 420).
- In Arabic, the sidebar is on the trailing (right) edge. The system mirrors
  it.
- The order is fixed (no drag to reorder).

### 3.4 Toolbar

| Placement | Item | Behaviour |
|---|---|---|
| `.navigation` (leading, after the sidebar toggle) | **Account switcher**, a capsule `[● Personal ⌄]` | `Menu`. Connected: the core's accounts with the active one checked, **Add account…** (shows the QR/link sheet the tray uses), and **Manage accounts…** (Settings › Accounts). Disconnected: the saved account only (disabled), "Connect to switch accounts", and Manage. The dot shape follows the state, so it does not rely on colour alone (iOS §4.1.1) |
| `.principal` | Window title: the current screen ("Home", "Peers", a device name) | Standard title. In device windows, the subtitle is the device's VPN IP |
| `.primaryAction` | **Search** (`.searchable(placement: .toolbar)`, prompt "Peers and devices") | ⌘F focuses it. Results replace the content area with a two-section list (Peers in this tunnel / Devices in your account), the same as iOS §4.4 (`HomeSearch.peers` + `DevicesStore` search). Esc clears it and returns |
| `.primaryAction` | **VPN toggle**, a `Toggle` with `.toggleStyle(.switch)`, label "VPN", value = status line in the tooltip | Same op as the hero power control and tray Connect. Disabled while busy, showing a small `ProgressView` beside it. Accessibility identifier `connectControl` |
| `.primaryAction` | Screen actions | Peers: **Ping all** (⌘R). Devices: **Sort** menu, **Refresh** (⌘R). Device page: **Refresh** (⌘R, one `SyncDeviceState`), a **Tools** menu, **Open in New Window**. These are grouped. On 26 a `ToolbarSpacer` separates them from search |
| `.primaryAction` | **More** (`ellipsis.circle`) | Copy VPN address, Copy diagnostics, Open web console, Your data and Wantastic |

The toolbar never has more than one prominent item, and has none on most
screens.

---

## 4. Screens

### 4.1 Home

The model is the iOS Home (`HomeViewState`, `HomeTiles.derive`,
`HomeAttention.pick`, `ExitPickerState`, `HomeSearch.recentPeers`), reused
unchanged from `WantasticAppModel`. Only the views are Mac.

Layout: a `ScrollView` with one column. Its max width is 880, centred, with
24 pt side margins. Below 620 pt the grid is 2×2; above, it is one row of 4.

```
╭────────────────────────────────────────────────────────────────────────╮
│ (✓)                                                         ╭──────╮   │  hero: heroOn gradient, 132 pt tall, r 26
│ Connected                                                   │  ⏻   │   │  power control 56 pt glass circle
│ Personal · 10.255.0.12 · 18 ms                              ╰──────╯   │  disconnected → [⏻ Connect] prominent capsule
╰────────────────────────────────────────────────────────────────────────╯
╭───────────────╮ ╭───────────────╮ ╭───────────────╮ ╭───────────────╮
│ (⇄)         4 │ │ (▤)         2 │ │ (↗)        On │ │ (▭)         6 │      4 tinted tiles (direct, relay, exit, devices)
│ Direct        │ │ Relayed       │ │ Exit node     │ │ Devices online│
│               │ │ 1 trying dir. │ │ nyc-exit      │ │ of 8          │
╰───────────────╯ ╰───────────────╯ ╰───────────────╯ ╰───────────────╯
╭────────────────────────────────────────────────────────────────────────╮
│ (!) Exit node not responding                                      ✕    │  attention card (one slot, HomeAttention)
│     nyc-exit isn't replying. Internet traffic stops until …            │
│     [ Choose another ]   [ Get help ]                                  │
╰────────────────────────────────────────────────────────────────────────╯
 THIS MAC                                  SHARING
╭──────────────────────────────────╮     ╭──────────────────────────────────╮
│ (#) VPN address  10.255.0.12  ⧉  │     │ (⌂) Share this Mac's local   [◉] │
│ (◷) Latency            18 ms     │     │     network                      │
│ (⇅) Traffic  ↓ 174 MB ↑ 23 MB    │     │ (↗) Allow this Mac as an     [◯] │
│ (⌁) Server   203.0.113.9:51820 ⧉ │     │     exit node                    │
│ (⚿) Public key  AbC…xyz        ⧉  │     │  footer: home.offerFooter (Mac)  │
╰──────────────────────────────────╯     ╰──────────────────────────────────╯
 RECENT PEERS                                                Show all ›
╭────────────────────────────────────────────────────────────────────────╮
│ (⇄) alex-macbook   10.255.0.6 · Direct · 26 s ago      14 ms  [▸ SSH] │
│ (⇄) build-server   10.255.0.5 · Direct · 48 s ago      15 ms  [▸ SSH] │
│ (▤) nas            10.255.0.7 · Relay · 1 min ago      39 ms         │
╰────────────────────────────────────────────────────────────────────────╯
```

- **Hero.** As iOS §4.1.2. On a Mac the hero is clickable only on the power
  control. The rest is static text. Hover shows a tooltip with the full status.
- **Tiles.** They behave as on iOS. A click goes to Peers (with the Direct or
  Relayed filter), opens the Exit sheet, or goes to Devices. Tiles are
  focusable with Tab, activated with Space, and show the focus ring.
- **Exit node sheet.** iOS §4.3 as a Mac sheet, 480×520, with a searchable
  list. It adds Tailscale's "recommended" row (M14): the lowest-latency online
  candidate is marked "Fastest", with no new logic beyond sorting
  `ExitPickerState` rows by latency. The tray's Exit submenu stays.
- **This Mac.** This merges the tray's address, latency and traffic rows and
  its "More" copy rows (server, public key) into one section. ⧉ copies.
- **Sharing.** The tray's Local access and Exit offer toggles use
  `PendingToggle` semantics. The Mac footer explains that offering the exit
  node routes others' internet traffic through this Mac.
- **Recent peers.** Up to five. A row click goes to Peers with that peer
  selected. The trailing quick action is the best available remote action
  (§8.3), only when known.
- **Disconnected.** The hero becomes `surface` with the prominent Connect
  capsule, and the tiles show "—" (not greyed). This Mac shows the address
  "—". Sharing toggles are disabled with the footer "Connect to change this."
- **Allow VPN configuration** (first connect on a new Mac) is attention card
  #1, the same as iOS.

### 4.2 Peers (this tunnel)

These are the tunnel's peers from the core status (no console sign-in
needed). The models are `PeerList.sections`, `PeerFilter`, `PeerBadge`,
`PeerList.pingText` and the ping op.

Layout (as the brief asks): a **`Table` with filter and search, and a
detail inspector**. Peers is a two-column split (sidebar | table), and the
selected peer's detail is in `.inspector` (macOS 14), 280–360 pt, toggled with
⌥⌘I. It opens automatically on the first selection.

```
 [ All 9 | Direct 4 | Relayed 2 ]                                       (filter, under the toolbar)
 ┌────┬────────────────┬─────────────┬────────┬────────┬─────────────┬───────────┬──────────┐
 │    │ Name         ▲ │ VPN IP      │ Path   │ Ping   │ Handshake   │ ↓ / ↑     │ Access   │
 ├────┼────────────────┼─────────────┼────────┼────────┼─────────────┼───────────┼──────────┤
 │(⇄) │ alex-macbook   │ 10.255.0.6  │ Direct │ 14 ms  │ 26 s ago    │ 1.2/0.3 GB│ [▸][▭]   │
 │(▤) │ nas            │ 10.255.0.7  │ Relay  │ 39 ms  │ 1 min ago   │ …         │ [▸]      │
 │ IDLE ─────────────────────────────────────────────────────────────────────────────────── │
 │(☾) │ old-laptop     │ 10.255.0.9  │ Relay  │ —      │ 2 h ago     │ …         │          │
 └────┴────────────────┴─────────────┴────────┴────────┴─────────────┴───────────┴──────────┘
```

- **Table.** Columns: status icon circle (24 pt), Name, VPN IP (monospaced,
  LTR), Path word (status text colour), Ping, Handshake, ↓/↑, **Access**
  (remote-access buttons, §8.3). All are sortable except Access. Default
  sort: Active first, then most recent handshake (`PeerList.sections` order).
  Idle peers come after a section row with the idle footer as its tooltip.
  Rows are keyed by `publicKey`. Columns can be hidden or reordered
  (`TableColumnCustomization`, persisted).
- **Filter.** A segmented control (All / Direct / Relayed with counts,
  `PeerFilter.counts`) in a bar under the toolbar. Search is the toolbar
  field (⌘F), and it filters the table in place while Peers is selected.
- **Inspector.** This is Peer detail (iOS §5.3) as a Mac form. It has the
  header card, the **Ping** prominent button (`count 4`, `interval 200 ms`,
  `timeout 1000 ms`) with min/avg/max/loss/jitter mini tiles, Connection rows
  (VPN IP, endpoint, P2P state, handshake, traffic, path explanation) and
  Keys. Then two Mac additions:
  - **Remote access** row: SSH / Screen Share / Remote Desktop buttons (§8)
    when known.
  - **Device page** row: "Open device page ›", shown when the console is
    signed in and a console device has this peer's public key (the join, §4.4).
- **Context menu (row).** Ping, Copy IP, Copy public key, SSH…, Screen Share,
  Remote Desktop, Use as exit node (when a candidate), Open device page,
  Open in New Window.
- **Keyboard.** ↑/↓ moves the selection, Return opens the device page, ⌘C
  copies the selected peer's IP, and Space pings it.
- **States.** These follow iOS §5.4 (disconnected → Connect; skeleton;
  empty; filter-empty; search-empty), each with Get help on errors.
- **Narrow windows.** Below 760 pt of content width, the Handshake and ↓/↑
  columns hide first, and the inspector overlays the table instead of
  splitting it.

### 4.3 Devices (console account)

These are the account's devices from `ListTenantPeers`, including offline ones,
with live `peer_event` updates. The existing `DevicesStore` is reused.

- **List column.** Rows show a status icon circle (online `direct` /
  offline `exitOff` + the word), name, and line 2 "VPN IP · OS/type · last
  seen". Trailing **remote-access buttons** (borderless icon buttons:
  `terminal` SSH, `rectangle.on.rectangle` Screen Share, `pc` Remote Desktop)
  are **click-to-open** on every row where the device reports the service.
  Each has a tooltip and accessibility label ("SSH to office-gw"). The data
  comes from **one** `WUSPService.ListDeviceStates` call when the Devices list
  first opens (and on ⌘R). Only the `Device.WUSP_RemoteAccess.` paths are
  extracted, off the main actor, and the rest of each snapshot is dropped.
  There is no timer. The hub refuses that bulk call under a tag-limited
  share, so there rows show buttons only after the device is opened. Rows
  are never probed (§8.4). Buttons for direct tools follow §8.5: when this
  Mac cannot reach the device (tunnel down, other account), they are shown
  dimmed with the reason as their tooltip, and a click explains it with Get
  help.
- **Toolbar.** Sort menu (name, status, last seen, type), Refresh (⌘R) and
  a filter menu (Online / Offline / Has remote access / Tag…).
- **Detail column.** The **Device page** (§5). Double-click or
  "Open in New Window" (⌥⌘O, §11) opens it as a device window.
- **Swipe-equivalents.** The context menu has Rename…, Remove… (destructive,
  with confirmation, and "this Mac" wording for this device), Copy IP, Open in
  browser.
- **Signed out.** The detail shows the sign-in card (iOS §6.3). The list
  column shows the tunnel peers with the banner "Sign in to see every device
  in your account, including offline ones." **[Sign in]**.

### 4.4 How Peers and Devices relate

They are mostly the same machines from two sources. The join key is the
**WireGuard public key** (`PeerInfo.publicKey` ⇔ console `Peer.publicKey`).

| Shown where | From the tunnel (Peers) | From the console (Devices) |
|---|---|---|
| Path (Direct / Relay / Trying), latency, handshake | yes | added to a Devices row when the join matches |
| Online/offline, OS, last seen, notes, tags, WUSP | added to the Peer detail "Device page" row when joined | yes |
| Remote-access glyphs | only when joined and the hub reports them | yes |
| Tools that go over the tunnel (SSH, VNC, RDP, web, Winbox) | yes | only when the device is also a peer in this Mac's tunnel (§8.5) |

**M1** asks whether to merge both into a single Tailscale-style "Devices"
list in Phase 2.

### 4.5 Console: Overview, Account, Billing

> **Update 2026-12-05.** Overview: one even row of four figures, the fleet
> uptime strip (status colours with icon + word, hollow no-data days, a
> value per day on hover), busiest devices, This Mac as a card with
> actions, and recent activity folded into sentences (repeats as "×7",
> unknown browsers named as such, eight rows until Show all) in a second
> column on wide windows. Account: profile edit (`UpdateTenantProfile`),
> password (`ChangePassword`), two-factor with an in-app QR code
> (`GetTwoFASettings`, `SetupTOTP`, `SetTwoFAMethod`), signed-in sessions
> with sign out (`ListTenantSessions`, `DeleteTenantSession`), recent
> sign-ins (the dashboard's login activity), Sign out and Delete account.

These reuse `OverviewView`, `AccountView` and the Console root dashboard
(iOS §6.1/§6.2) with Mac sizing:

- **Overview.** The account card, the four tiles (Devices online, Fleet
  uptime — the average of days with data only, skipping no-data days, the
  existing rule — Traffic, Recent activity), a "This Mac" card, and Recent
  activity rows. Tiles navigate to Devices or scroll to Activity.
- **Account.** Profile rows (read-only) + "Edit in browser", **Sign out**,
  and a last section with **Delete account…** (destructive). The deletion
  sheet keeps `deletionEmail`, `deletionPassword`, `confirmDeletion` and
  `cancelDeletion`. It is reachable from the tray (About › Delete account…),
  Settings › Console and the Account page.
- **Billing.** Plan + status words only. No links, no prices, no upgrade
  (App Review 3.1.1).

### 4.6 Settings window (⌘,)

This is a preferences-style window (toolbar tabs, fixed width 560, height fits
the content).

| Tab | Symbol | Content (iOS §7 sections) |
|---|---|---|
| **General** | `gearshape` | Open at login (M14) (Direct: `SMAppService.mainApp`; App Store: `SMAppService.mainApp`, off by default) **[VERIFY App Store review accepts a login item toggle]**. Show the window when Wantastic opens (default on). Terminal: font size, Option as Meta, scrollback |
| **Accounts** | `person.2` | The account list (initials circle, name, IP, ✓ active), **Add account…**, Rename…, Remove… The footer "Connect to manage accounts." when the extension is down |
| **Console** | `rectangle.3.group` | Signed in as …, Sign out, **Delete account…** (danger, `settingsDeleteAccount`) |
| **Privacy** | `hand.raised` | Your data and Wantastic (the declaration in review mode), Privacy Policy ↗, Terms ↗, **Saved SSH keys and passwords** (the Keychain items this app made, each deletable), **Known hosts** (fingerprints, each removable) |
| **Diagnostics** | `stethoscope` | Copy diagnostics, Share diagnostics… (`NSSharingServicePicker`), Reset VPN configuration… (danger, confirm), firewall stealth notice (from the tray's `FirewallStealth`) |
| **About** | `info.circle` | Version, core version, licenses (incl. SwiftTerm MIT, swift-nio-ssh Apache-2.0), source link, project licence |

Language: the app follows the system per-app language (System Settings ›
General › Language & Region › Applications). A "Change in System Settings ↗"
row in General deep-links there.

---

## 5. Device pages

### 5.1 Device page layout (macOS)

```
╭────────────────────────────────────────────────────────────────────────╮
│ [photo]  ● Online · RouterOS · hAP ax³                                  │  header card (surface, r 26)
│          office-gw                                                     │  name (title2 bold), product line
│          10.255.0.20  ⧉   ·   203.0.113.40 (DE)  ⧉                     │  VPN IP / public endpoint
│  [ ▸ SSH ]  [ ▭ Screen Share ]  [ ⊞ Remote Desktop ]  [ ◎ Web page ]  [ Winbox ]   [ Ping ] │
╰────────────────────────────────────────────────────────────────────────╯
 ( Overview )( Interfaces )( Wi-Fi )( Cellular )( LAN )( Users )( Firewall )( Routes )( Tools )( More ⌄ )
 ─────────────────────────────────────────────────────────────────────────  tab strip (capsule chips; glass on 26)
  tab content: cards, tiles, tables (opaque surfaces)
```

- **Header actions.** Only actions that apply are shown (the rules are in
  §8). At most one is prominent: **SSH** if available, otherwise none. The
  rest are `.glass`/`.bordered` capsules. Unavailable actions are hidden,
  not disabled. "Why is SSH missing?" is answered in the Tools tab's
  remote-access card.
- **Tab strip.** It shows only the tabs that have data (the same visibility
  rules as the web: `hasFiber`, `hasOlt`, `hasLan`, `hasOsUsers`,
  `hasWantasticMesh`, `hasEasyMesh`, `supportsRouterOS`, `supportsWinbox`,
  WUSP stale), ported to Swift in `DeviceTabCatalog`. Tabs that do not fit go
  into **More ⌄**. Keyboard: ⌃Tab / ⌃⇧Tab cycles, and ⌥⌘1…⌥⌘9 jumps.
- **Staleness.** When the WUSP snapshot is old (web `wuspDataIsStale`), a
  thin banner reads "Last reported 3 h ago" with **Refresh** (one
  `SyncDeviceState`). Refresh is never automatic.
- **Write access.** If `viewerCanWrite == false` (a shared device),
  write actions are hidden, and the header shows "Shared by {owner} · View
  only".

### 5.2 Tab inventory: web → native, with RPCs and phase

The RPCs are the ones the web console calls today. The effective gate on the
hub is the tenant dispatcher (`tenant_proxy.go` `switch msg.Service` →
`handleTenantPortal`, `handleTenantPeerService`, `handleWUSPService`, …),
plus the per-handler permission checks (`authorizeWUSPPeer`,
`DevicesRead/DevicesWrite`). See §14.1 for a note on the unused
`MessageValidator` allow-list. The native client today sends only
`TenantPortalService`, `TenantPeerService` and `TenantBillingService`. Every
other service below is new client code, but the hub handlers already exist
unless marked **[HUB]**.

Phases: **1a** is the owner's named minimum for this build. **1b** is the
remaining read-only tabs (the same single `GetDeviceState` call, so no new
RPC). **2** is writes, operations and heavy views. **M3** decides whether
1b ships in this build.

| Native tab (web source) | Content | RPCs (all exist unless marked) | Phase |
|---|---|---|---|
| **Overview** (`DeviceOverview`, `WuspOverview`) | Status tiles (uptime, traffic 24 h, latency, last seen); ping graph; addresses (`DeviceAddresses`, LAN addresses from the snapshot); product photo/identity; location (GNSS or IP) map (`MapKit`); WUSP summary cards (CPU/mem/storage, daily speed-test result from `WUSP_NetworkTelemetry` — read only); **Remote access card** (§8.2) | `TenantPeerService.GetTenantPeer`, `GetTenantPeerStats`, `TenantPortalService.GetTenantTopology` (geographic, for product + location), `WUSPService.GetDeviceState`, `RouterOSService.GetOverview` (RouterOS only) | 1a |
| **Interfaces** (`WuspInterfacesCard`, `WuspFieldSection` for `Device.IP.`, `Device.Ethernet.`, `WUSP_TrafficTelemetry`) | A `Table`: name, type, status, IPv4/IPv6, MAC, speed, ↓/↑ with sparkline (Swift Charts from the telemetry history) | `WUSPService.GetDeviceState` | 1a |
| **Wi-Fi** (`WuspWiFiRadioCard`, `WuspWiFiTelemetry`, `WuspWiFiStations`, `WuspWiFiStationDetail`, `links/*`) | Radio cards (band, channel, width, tx power, noise, utilisation sparkline); SSIDs; stations `Table` (signal bars, rate, CCQ, uptime) with station detail in a sheet. **Links** (airOS-style link cards, both ends) | `GetDeviceState`; Links: `TenantPortalService.GetTenantLinks` | 1a (radios, SSIDs, stations); Links 1b; antenna inputs (`SetTenantLinkAntenna`) 2 |
| **Cellular / 5G** (`CellularRadioView`, `CellularSignalHistory`, `CellularTowerCard`, `CellularTowerMap`, `WuspGnssCard`) | Modem/SIM/APN, RAT, band, RSRP/RSRQ/SINR with signal bars and history chart, serving cell + tower card + map, GNSS | `GetDeviceState`, `TenantPortalService.GetTenantCellularTower` | 1a (read). SMS list/send (`SendOperate` `WUSP_CellularControl…ListSMS()/SendSMS()`) 2 |
| **LAN** (`WuspNeighborsTab`) | Neighbours `Table` (IP, MAC, vendor, interface, last seen) | `GetDeviceState` | 1b |
| **Users** (`WuspOsUsersTab`, Windows/macOS) | Local accounts + live sessions (console/RDP) | `GetDeviceState` | 1b read. Actions (`SendOperate` `WUSP_OSUsers.*`: log off, enable/disable, admin, create/delete, reboot) 2, with the agent's `SupportedOperations` gate and confirmations |
| **Firewall** (`WuspFirewallCard`, `Settings*Firewall`) | Firewall enable/type, NAT, rule list when the model has one, throughput | `GetDeviceState` | 1b read; edits (`SendSet/Add/Delete`) 2 |
| **Routes** (`Device.Routing.`, `SettingsOnuRoutes`) | Forwarding `Table` (destination, gateway, interface, metric, origin) | `GetDeviceState` | 1b read; edits 2 |
| **DNS & DHCP** (`SettingsDns`, `SettingsDhcp`, `Device.DHCPv4/6`, `WUSP_DNS`) | Resolver state, leases `Table` | `GetDeviceState` | 1b read; edits 2 |
| **Mesh** (`WuspWantasticMeshTab`, `WuspEasyMeshTab`) | Read-only topology and paths view | `GetDeviceState` (+ `wisp_event`/`links_event` events) | 2. The agent `internal/wusp/*wantasticmesh*` files are not touched |
| **Fiber** (OLT `WuspFiberTab`, `WuspOltControls`, `olt/*`; ONU `WuspOnuTab`) | OLT: PON ports grid, ONUs, alarms, profiles, logs; ONU: optical DDMI, GEM, activation | `GetDeviceState`, `SendOperate` (`WUSP_OLT.*`), `SendSet` | 2 (the largest web surface; port `oltPages`, `oltControls` logic to Swift) |
| **Logs** | No generic device-log source. OLT logs live in `WUSP_OLT`; RouterOS logs are available through `RouterOSService.ListResource("/log")` | OLT: `GetDeviceState`; RouterOS: `ListResource` | 2. **[AGENT][HUB] missing**: a generic `Device.DeviceInfo.VendorLogFile`/syslog tail for Linux/macOS/Windows agents |
| **Settings** (`WuspSettings`, `settings/*`) | Schema-driven setting cards (Wi-Fi, cellular, DNS, DHCP, time, exit node, firewall, neighbours, OS users) | `SendSet`, `SendAdd`, `SendDelete`, `GetSupportedDM` | 2 |
| **Data model** (`DeviceWuspDataModel`, `JsonTree`) | An `OutlineGroup` tree of the raw snapshot, with copy path/value | `GetDeviceState`, `GetSupportedDM` | 2 |
| **Backups** (`DeviceBackups`, `WuspSnapshotsTab`) | Config snapshots: list, create, rename, delete, download, restore | `WUSPService.ListSnapshots`, `CreateSnapshot`, `UpdateSnapshot`, `DeleteSnapshot`, `GenerateBackupToken`/`GenerateUploadToken`, `ProvisionDevice` | 2. **[HUB] VERIFY**: download today goes through the cookie-authenticated `/api/snapshot/download(-ticket)`. The app needs a ticket path that accepts the native console session |
| **RouterOS** (`DeviceRouterOS`) | RouterOS workspace (resources by path) | `RouterOSService.GetOverview`, `ListResource`, `AddResource`, `UpdateResource`, `DeleteResource` | 2 (overview card in Overview 1a) |
| **Information** (`DeviceInformation`) | Name, notes (edit/save), tags, offline alert, created/last seen, client type, fingerprint | `UpdateTenantPeer` / `UpdateTenantPeerNotes`, `SetPeerNotification`, `RemoveTenantPeer` (already native) | 1a (move today's native detail here) |
| **Configuration** (`DeviceConfiguration`) | Setup config / install commands / QR for the device | `GetTenantPeerConfig` | 2 |
| **Tools** (`DeviceTools`) | §6 | §6 | 1a for the Phase 1 tools |
| **Terminal** (`DeviceTerminal`, `SSHTerminal`) | Saved SSH users for this device and recent sessions; **New SSH session** | Native: none (direct). Hub-relayed fallback: `TenantWebSSHService.CreateTenantWebSSHSession` + `ssh_stream_start/ssh_stream/ssh_stream_close` frames | 1a native; hub-relayed **M4** |
| **Winbox** (`pages/Winbox`, `WinboxAccessDialog`) | Saved Winbox accounts for this device | `TenantPeerService.List/Create/Update/Delete/DuplicateTenantWinboxSession`, `ClearTenantWinboxCredentials` | Open-in-Winbox 1a; account management 2 |

### 5.3 Data rules

- **Reading.** Opening a device page does exactly one
  `WUSPService.GetDeviceState` (the hub's stored snapshot; 8 s timeout as on
  the web) plus the console reads. Tabs read the same parsed snapshot. A tab
  switch makes no network call.
- **Refresh** (⌘R or the toolbar button) does one
  `WUSPService.SyncDeviceState` (90 s hub timeout; the old data stays visible
  with a progress bar in the header) and then `GetDeviceState`.
- **No timers.** There are no periodic syncs, pings or scans. Live online
  state comes from the console's `peer_event`/`peer_status` events, which are
  already pushed.
- **Caching.** The last snapshot per device is held in memory for the session
  (the `ResponseCache` pattern) and shown with its age while a refresh runs.
- **Sizes.** Snapshots can be large (OLT). Parse off the main actor, and
  give tables `Table` row virtualisation.

---

## 6. Tools

Each tool is a sheet from the device page header or the Tools tab (480–720 pt
wide, resizable), or a window (Terminal). Each tool states its **vantage
point**, meaning where the packets come from, because the results differ:

| Vantage | Meaning | Needs |
|---|---|---|
| **From this Mac** | Packets leave this Mac through its Wantastic tunnel | Tunnel connected; the device is a peer of this Mac (same account) and access rules allow it (§8.5) |
| **From the Wantastic hub** | The hub runs it | Console sign-in |
| **From the device** | The agent on the device runs it (USP Operate) | Agent support |

### 6.1 Ping (Phase 1a)

- **From this Mac:** the existing core op `TunnelController.ping(ip:count:intervalMs:timeoutMs:)`
  (the iOS Peer detail ping). It shows the path (direct/relay).
- **From the hub:** `TenantPeerService.PingTenantPeer`, streaming
  (`StreamPingTenantPeer` on the hub; `ConsoleClient.stream(...)` already
  supports `stream_started/stream_data/stream_end`). It works for devices not
  in this Mac's tunnel.
- **UI.** A vantage picker (segmented) with the default "From this Mac" when
  reachable, otherwise "From the hub". Packets 4 (1–100, the web's
  `MAX_PING_PACKETS` [VERIFY value]) and timeout. **Start** is prominent. A
  live Swift Charts line of RTT per sequence, then the min/avg/max/loss/jitter
  mini tiles (iOS §5.3). Copy results. Get help on failure.

### 6.2 Traceroute (Phase 1a, From this Mac only)

**No traceroute exists anywhere today**: not in the web console
(`DeviceTools` offers ping and port scan only), not in the tenant RPCs, and
not as an agent Operate command. Phase 1 builds it in the app:

- **From this Mac, app-side.** It uses non-privileged ICMP datagram sockets
  (`socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)` + `IP_TTL`, reading
  `ICMP_TIMXCEED` replies), 3 probes per hop, max 30 hops, and 1 s per probe.
  **[VERIFY]**: these sockets must work inside the App Sandbox with only
  `network.client`, and time-exceeded replies must be delivered to a
  `SOCK_DGRAM` ICMP socket on macOS 14/26. If either fails, traceroute moves
  to Phase 2: Darwin has no unprivileged UDP-probe alternative, and a core
  (Go) op is out of scope for this run.
- **Targets.** Two are offered, with an honest explanation:
  - "Through Wantastic" (the overlay IP): the hops inside the tunnel are
    hidden by WireGuard, so expect 1–2 hops. This answers "is the tunnel path
    up?".
  - "Internet path to the device" (the device's public endpoint from
    `Peer.endpoint`): the real underlay path. This is useful for P2P/NAT
    questions.
- **UI.** A `Table` (hop, address, reverse name — only on click, since
  reverse lookup is not automatic — and RTT ×3), Stop, Copy as text.
- **From the device:** **[AGENT] missing**: `Device.IP.Diagnostics.TraceRoute()`
  (TR-181) in wantasticd's operate handler. The hub path is generic
  (`WUSPService.SendOperate`), so the hub needs nothing. Phase 2.

### 6.3 SSH terminal (Phase 1a)

The details are in §7. From the header **SSH** button: if a saved user exists,
connect at once; otherwise show the connect sheet (user, auth, port 22 or the
detected port).

### 6.4 Web page (Phase 1a)

- **Ports.** In order: the device's scanned web ports (`discovered_ports`,
  web `deviceWebPort` ranking: confirmed HTML first, HTTPS before HTTP), then
  family defaults (RouterOS, OpenWrt, airOS, OLT: 80/443). There is no new
  probing.
- **Direct (default).** Open `http(s)://<overlay-ip>:<port>/` in the user's
  default browser with `NSWorkspace.open`. The browser reaches the overlay
  through the system route the tunnel installed. This is the simplest
  reliable path on a Mac that is a tunnel member.
- **Through the hub (WebProxy).** For when the device is not reachable from
  this Mac (§8.5). The fallback is to open the **web console's** device Tools
  page in the browser (`ConsoleLink.marked`, `client=app-mac`), where the
  in-console browser runs. **[HUB] VERIFY**: a deep link that opens the
  in-console browser straight to a port (`/devices/<id>/tools?open=web&port=`)
  does not exist yet.
- **Native WebProxy browser** (Phase 2 by default; the brief puts WebProxy in
  Phase 1, so it is owner decision **M13**): a `WKWebView` with a
  `WKURLSchemeHandler` (`wantastic-proxy://`) that multiplexes requests over
  `WebProxyService.CreateWebProxySession` + the `StreamHTTP`/wpmux stream on
  the encrypted console channel. This is a large piece (it needs a Swift
  wpmux client and WebSocket upgrade handling).

### 6.5 Winbox (Phase 1a)

- Shown when `peer.hasWinbox` or the device family is RouterOS.
- **Open in Winbox.** Launch MikroTik's WinBox for macOS with
  `NSWorkspace.openApplication(at:configuration:)`, with
  `configuration.arguments = [<overlay-ip>:8291, <user>]` (no password on the
  command line) **[VERIFY: WinBox 4 macOS bundle id, argument syntax, and that
  a sandboxed app may pass arguments]**. If WinBox is not installed: the
  message "WinBox isn't installed" with **Get WinBox** (opens mikrotik.com
  download) and **Copy address**.
- The saved Winbox accounts (hub-side credentials) appear in Phase 2. Phase 1
  never reads stored Winbox passwords.

### 6.6 Screen Share (Phase 1a)

- Shown when a VNC service is known (§8).
- **Open.** `NSWorkspace.open(URL("vnc://<overlay-ip>")!)` (port 5900 is
  implicit; another port uses `vnc://ip:port`). The system Screen Sharing app
  opens and asks for credentials itself. Wantastic never handles VNC
  passwords.

### 6.7 Remote Desktop (Phase 1a)

- Shown when RDP is known (§8).
- **Open.**
  1. Write `<device-name>.rdp` to the app's temporary directory
     (`FileManager.temporaryDirectory/rdp/`, overwritten per device, deleted
     at quit) with:
     ```
     full address:s:<overlay-ip>:<port>
     prompt for credentials:i:1
     administrative session:i:0
     screen mode id:i:2
     use multimon:i:0
     authentication level:i:2
     enablecredsspsupport:i:<1 if NLA else 0>
     ```
     There is no username or password in the file.
  2. Open it with Microsoft's **Windows App**:
     `NSWorkspace.open([file], withApplicationAt: <url for bundle id "com.microsoft.rdc.macos">, configuration:)`
     **[VERIFY bundle id; file quarantine from a sandboxed writer; that
     Windows App imports and connects rather than only adding a bookmark]**.
  3. If it is not installed: the message "Remote Desktop needs Microsoft's
     Windows App" with **Get Windows App** → `macappstore://apps.apple.com/app/id1295203466`
     **[VERIFY id]** and **Copy address**.

### 6.8 Phase 2 tools

| Tool | Source | Status |
|---|---|---|
| **Port scan** | `PeerService.StartPortScan/Pause/Resume/Stop` + `StreamPortScanStatus` (hub scans) | Hub ready. User-initiated only; never automatic |
| **Config backup / download / restore** | WUSP snapshots (§5.2 Backups) | **[HUB] VERIFY** the download ticket for app sessions |
| **Reboot / factory reset** | `WUSPService.SendOperate` `Device.Reboot()`, `Device.FactoryReset()` | Hub ready. Write access only; confirmation; factory reset needs the name typed |
| **Speed test (on demand)** | **[AGENT][HUB] missing**. The agent only runs its own daily test (`WUSP_NetworkTelemetry`, "read never starts a test"). The daily result shows in Overview from 1b | **M5**: add an on-demand Operate, or keep daily only |
| **Ping/trace from the device** | **[AGENT] missing**: `Device.IP.Diagnostics.IPPing()` / `TraceRoute()` (only the OLT management ping exists) | Phase 2 |
| **SMS (cellular)** | `SendOperate` `WUSP_CellularControl.Interface.{i}.SendSMS()/ListSMS()` | Hub ready |
| **OS user actions** | `SendOperate` `WUSP_OSUsers.*` | Hub ready |
| **Hub-relayed terminal** | `CreateTenantWebSSHSession` + `ssh_stream*` frames | Hub ready. The native client needs the SSH frame types (**M4**: Phase 1 or 2) |

---

## 7. Native SSH terminal

### 7.1 Stack

- **SwiftTerm** (MIT), pinned `exact: "1.99.5"` — the latest tag on
  2026-12-05; tags are `vX.Y.Z` **[VERIFY 1.99.x is a release line, not a 2.0
  pre-release; if it is, pin the newest 1.x]**. It provides `TerminalView`
  (AppKit) and `TerminalView` (UIKit), and handles emulation, selection,
  scrollback and resize.
- **swift-nio-ssh** (Apache-2.0), pinned `exact: "0.15.3"` (the latest tag),
  together with its transitive `swift-nio` and `swift-crypto` at the versions
  it resolves, recorded in `Package.resolved`. It needs Swift ≥ 6.1 (Xcode 27
  is fine).
- New target **`WantasticTerminal`** (macOS + iOS): an `SSHSession` actor (NIO
  `ClientBootstrap` → `NIOSSHHandler` → session channel with PTY request,
  shell, `window-change`), `SSHCredentialStore` (Keychain), `KnownHostsStore`,
  `OpenSSHKeyParser`, and the SwiftTerm bridge.

### 7.2 swift-nio-ssh limits

These limits drive owner decision **M4**. swift-nio-ssh offers "modern
primitives only": **key exchange is x25519 only** (curve25519-sha256), host
and user keys are **Ed25519 and ECDSA P-256/384/521**, the cipher is **AES-GCM
only**, and there is **no RSA**, no known_hosts parser and no OpenSSH key-file
parser. So:

| Target | Expected |
|---|---|
| macOS / modern Linux (OpenSSH ≥ 6.5) | Works (curve25519, ed25519 host key, aes-gcm) |
| Windows OpenSSH Server | Works (same algorithms) **[VERIFY]** |
| OpenWrt **dropbear** | Often fails: older builds have RSA-only host keys or no AES-GCM **[VERIFY per version]** |
| **RouterOS** | Likely fails on many versions (RSA host keys; cipher set) **[VERIFY on v7]** |

**When negotiation fails,** the terminal shows: "This device's SSH server
uses older encryption the built-in terminal doesn't support." It offers
**Connect through Wantastic hub** (the hub-relayed path, which uses the hub's
full SSH client and renders in the same SwiftTerm view) **[M4]**, **Copy ssh
command** (`ssh user@ip`, for the system Terminal), and Get help.

Work that the libraries do not provide (all in `WantasticTerminal`):
- **Known hosts.** A per-device store `{accountID, deviceID or IP, port} →
  [algorithm, SHA256 fingerprint, firstSeen]` in an App Group file (a public
  key, not a secret).
- **TOFU.** On first connect, show a sheet with the fingerprint
  (`SHA256:…`, monospaced) and **Trust and connect** / Cancel. On a mismatch,
  block the connection with a hard error ("The device's identity changed"),
  showing both fingerprints and **Remove saved key** (in Settings › Privacy, and
  here behind a second confirmation). Never auto-accept.
- **Keys.** **Generate key** (Ed25519, private key in the Keychain), **Copy
  public key** (OpenSSH format) for `authorized_keys`, and **Import key…**
  (OpenSSH `openssh-key-v1` Ed25519/ECDSA; encrypted keys need bcrypt-pbkdf
  + AES-CTR to decrypt, which is extra work → Phase 1 supports unencrypted
  and passphrase-protected Ed25519 only **[VERIFY effort]**). RSA keys are
  refused with an explanation.
- **Credentials only in the Keychain.** `kSecClassInternetPassword` (server =
  device ID, protocol SSH, account = username) for passwords, and
  `kSecClassKey` for private keys. They are not synchronizable,
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, and never in
  `UserDefaults`, files or logs. "Save password" is opt-in per connection.
  Diagnostics redact usernames and hosts (`DiagnosticsReport.redact`).

### 7.3 macOS terminal windows

```
┌─ ● ● ●  admin@office-gw ─────────────────────────────── [+] ┐   window tabs: one per session (⌘T)
│ ┌ admin@office-gw ┐┌ root@nas ┐                            │
│ admin@office-gw:~$ █                                         │   SwiftTerm TerminalView (opaque), 13 pt SF Mono
│                                                              │
├──────────────────────────────────────────────────────────────┤
│ ● Connected · 10.255.0.20:22 · Direct · ed25519 SHA256:3f…  │   status bar (11 pt, textSecondary)
└──────────────────────────────────────────────────────────────┘
```

- **Window.** 720×460 default (80×24 at 13 pt), min 480×300, resizable. A
  resize sends `window-change` (debounced 100 ms). Title: `user@device`.
- **Tabs and windows.** Native window tabbing. ⌘T opens a new session to the
  same device (same credentials), and ⌘N a new window to it. "New SSH
  Session…" (⇧⌘K) opens a device picker.
- **Keyboard.** All keys go to the terminal except app shortcuts. ⌘C copies
  the selection (or nothing; ⌃C goes to the remote). ⌘V pastes, and
  multi-line paste uses bracketed paste with a confirm sheet over 5 lines.
  ⌘A selects all, ⌘K clears the scrollback, ⌘+/⌘−/⌘0 change the font size,
  and ⌘F finds in the scrollback (Phase 2). Option as Meta is a Settings
  toggle (default off, so Option still types characters for de/fr/es users).
- **Copy/paste.** Selection copy, right-click menu (Copy, Paste, Select
  All, Clear, Copy ssh command).
- **Lifecycle.** A disconnect shows a line in the terminal ("Connection
  closed") and a **Reconnect** button in the status bar. Closing a connected
  tab asks first. The tunnel going down ends sessions with "The VPN
  disconnected." The app never reconnects silently.
- **Accessibility.** SwiftTerm exposes the buffer to VoiceOver as a text
  area **[VERIFY]**. The status bar is a separate element, and the bell is
  both visual and audible (system setting).

### 7.4 iOS terminal

- Shown full-screen (`fullScreenCover`) with SwiftTerm's UIKit `TerminalView`
  in a `UIViewRepresentable`. Top bar: Done, the title, and a **Keys** menu.
- **Accessory key row** (`inputAccessoryView`, glass on 26): Esc · Ctrl
  (sticky) · Tab · ↑ ↓ ← → · `|` `~` `/` `-` · a Paste button. 44 pt targets.
- **Hardware keyboard.** `UIKeyCommand` for ⌘C/⌘V/⌘K/⌘+/⌘−, with
  `wantsPriorityOverSystemBehavior` for arrows/Esc **[VERIFY]**.
- **Background.** iOS suspends the socket. On return, show "Session ended
  while Wantastic was in the background" + **Reconnect**. (No background
  modes are requested for this.)
- One session at a time on iPhone; iPad gets multiple windows (scenes).

---

## 8. Remote-access detection

### 8.1 The rule

Detection is passive first:
1. The **agent** reports its own enabled remote-access services in WUSP,
   read from its own settings and its own listening-socket table. It never
   scans.
2. **Only for devices without that field** (routers, old agents, iOS/Android
   peers), the Mac app may make **one TCP connect check to 22, 5900 and 3389
   on that device's overlay IP**. This happens **only when the user opens the
   device** (device page or Peer detail), with a short timeout, and never as a
   range sweep (§8.4).

### 8.2 New WUSP object `Device.WUSP_RemoteAccess.` [AGENT][HUB]

| Path | Type | Meaning |
|---|---|---|
| `Device.WUSP_RemoteAccess.CollectedAt` | dateTime | When the agent last read it (on the Get) |
| `…Platform` | string | `macos` \| `windows` \| `linux` |
| `…ServiceNumberOfEntries` | unsignedInt | ≤ 8 |
| `…Service.{i}.Kind` | string enum | `ssh` \| `vnc` \| `rdp` |
| `…Service.{i}.Product` | string | `macOS Remote Login`, `macOS Screen Sharing`, `macOS Remote Management`, `Windows Remote Desktop`, `OpenSSH Server`, `xrdp`, `VNC server`, or empty when unknown |
| `…Service.{i}.Port` | unsignedInt | The listening port (Windows RDP: `RDP-Tcp\PortNumber`) |
| `…Service.{i}.Enabled` | string enum | `true` \| `false` \| `unknown`, from the OS setting |
| `…Service.{i}.Listening` | boolean | A TCP listener exists on `Port` |
| `…Service.{i}.BindScope` | string enum | `any` \| `loopback` \| `address` (bound to a specific non-loopback address) |
| `…Service.{i}.RequiresNLA` | boolean | RDP only (`WinStations\RDP-Tcp\UserAuthentication`) |

**Collection.** It is passive: read when the hub asks for the path, with no
timer, following the OSUsers model's rules. It is read-only: no Operate, no
Set. Bounded: 8 entries. Values are capped by the hub's
`snapshot_limits.go`.

| Platform | Settings source | Socket source (no process spawning, no scanning) |
|---|---|---|
| **macOS** | Remote Login: launchd `com.openssh.sshd` enabled; Screen Sharing: `com.apple.screensharing` enabled; Remote Management: the ARD agent `com.apple.RemoteDesktop.agent` present and enabled. These are readable by the root daemon (Direct flavour). **[VERIFY]** what the **sandboxed** Network Extension (App Store flavour) can read; where it cannot, report `Enabled = unknown` and rely on `Listening` | `sysctl net.inet.tcp.pcblist_n` (LISTEN state, local port/address) **[VERIFY readable from the NE sandbox]**. Note: macOS Screen Sharing is socket-activated by launchd, so the listener exists whenever the service is on |
| **Windows** | `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\fDenyTSConnections` (0 = enabled), `…\WinStations\RDP-Tcp\PortNumber`, `UserAuthentication`; OpenSSH: `sshd` service start type/state via SCM query (read-only) | `GetExtendedTcpTable(TCP_TABLE_OWNER_PID_LISTENER)` for the RDP port, 22 and 5900 |
| **Linux** | none (no portable setting) → `Enabled = unknown` | `/proc/net/tcp` and `/proc/net/tcp6`, state `0A` (LISTEN), ports 22, 5900 and 3389. `Product` stays empty (no `/proc/*/fd` walk) |
| RouterOS, OpenWrt, OLT, ONU, mobile | object absent → §8.4 | — |

**Touch points** (the WUSP extension checklist):
- **wantasticd:** new model file `internal/wusp/remote_access.go` + its
  registration in `broadband.go`; collectors
  `internal/wusp/platforms/remoteaccess_{darwin,windows,linux}.go` + `_stub.go`;
  tests. Do not touch `internal/wusp/*wantasticmesh*`.
- **TunnelHub:** copy the model file into the hub's `internal/wusp` +
  `broadband.go`; add `{"Device.WUSP_RemoteAccess."}` to
  `syncDeviceStatePathGroups` (`internal/wuspcontroller/controller.go`);
  add `Device.WUSP_RemoteAccess.Service.` to the `NumberOfEntries` pruning
  allowlists in `controller.go` **and** `server.go`.
- **Rows in Phase 1** need no new hub RPC: `WUSPService.ListDeviceStates`
  (exists; returns every device's stored `device_snapshot`) is called once
  when the Devices list opens (§4.3). It is a heavy reply for fleets with
  OLTs.
- **TunnelHub summary [HUB], Phase 2 optimisation:** a compact
  `remote_access` field on the tenant peer (`ListTenantPeers`/`GetTenantPeer`):
  `[{kind, port, enabled, listening}]`, derived from the stored snapshot at
  read time. It replaces the bulk call and also works under tag-limited
  shares.
- **Web console** (design only): a "Remote access" card in WUSP Overview
  (rows: SSH · port 22 · On; Screen Sharing · 5900 · On; Remote Desktop ·
  3389 · On · NLA required), and glyphs in the Devices table. Actions in the
  web are "Open SSH terminal" (the hub path) and "Copy address". vnc:// and
  .rdp are offered on the web only with the note "Works from a computer
  connected to Wantastic".

**Overlay reachability caveat [AGENT VERIFY].** A listener on the device is
only usable if a TCP connection to the device's overlay IP reaches the host
stack, and the host firewall admits it:
- **macOS** (utun): reaches the host. The macOS application firewall may
  prompt or block.
- **Windows** (Wintun): reaches the host, but the built-in "Remote Desktop –
  User Mode (TCP-In)" rule is often scoped to Domain/Private profiles. If
  the Wantastic adapter is classed as **Public**, RDP is blocked even though
  `Listening = true`. The agent could report the adapter's network category
  (a possible `…AdapterProfile` field, **M7**).
- **Linux:** TUN mode reaches the host. In userspace-netstack mode, inbound
  connections to the overlay IP need a forwarder to the host
  (`internal/device` has one only for exit-node traffic today) → **[AGENT]
  verify per mode**.

### 8.3 Resolving what to show

```
services(device) =
  if WUSP_RemoteAccess present (hub summary or snapshot):
      kinds where Listening && Enabled != false && BindScope != loopback
  else if user opened this device && tunnel reaches it (§8.5):
      one-shot check results (§8.4)
  else: unknown → show nothing
```

| Kind | Action | Label | Symbol |
|---|---|---|---|
| ssh | Built-in terminal (§7) | "SSH" | `terminal` |
| vnc | `vnc://ip[:port]` → Screen Sharing | "Screen Share" | `rectangle.on.rectangle` |
| rdp | `.rdp` → Windows App | "Remote Desktop" | `pc` |

These appear as click-to-open buttons on **every Devices row** and in the
Peers table's Access column (both when known), on the **device page
header**, in the **Peer detail** Remote access row, in the **row context
menus**, Home recent peers (best one only), and
the **Tools** tab's remote-access card. The card also explains absences: "SSH
is off on this device", "Screen Sharing listens only on this device itself",
"Not reachable from this Mac — check access rules" + Get help.

### 8.4 The one-shot TCP check (app, for devices without the field)

- **When.** Only when the user opens that device's page or Peer detail, and
  only if the device has no `WUSP_RemoteAccess` data.
- **What.** Three `NWConnection`s in parallel to `<overlay-ip>:22`, `:5900`,
  `:3389`, with a **1.5 s** timeout each. It closes immediately after the
  connection is ready, and sends no payload.
- **Never.** No other ports, no ranges, no retries, no repeat on tab switches,
  nothing from list rows, Home, search or the tray, and nothing when the
  tunnel is down or the device is not a peer of this Mac.
- **Cache.** The result is kept in memory for that device for 10 minutes or
  until the tunnel reconnects. The Tools card shows "Checked 3 min ago ·
  Check again" (a manual re-check, same rules).
- **Words.** "Open" / "No answer". A no-answer is never called "closed" or
  "off": it may be ACL, firewall or timeout.

### 8.5 Reachability precondition for every direct tool

SSH (native), Screen Share, Remote Desktop, Winbox, Web page (direct), the TCP
check, Ping and Traceroute "from this Mac" need **all** of:

| Condition | If false | Get help |
|---|---|---|
| The tunnel is connected | Buttons are dimmed with the reason as the tooltip. The Tools card says "Connect to use remote access." with **Connect** | yes |
| The device is a peer of this Mac's tunnel (public-key join, §4.4). This fails when the Mac's active VPN account differs from the console account | "This device is in another account than this Mac's VPN ({account}). Switch account to reach it." + **Switch account** (toolbar menu) | yes |
| Access rules allow this Mac → device (`strict_acl` tenants) | Asked up front when the user opens a device: one `TenantPortalService.CheckTenantAccess` (`source_peer_id` = this Mac, `dest_peer_id` = device, `protocol` 6, `dest_port` 22/5900/3389) per known service. The reply gives `allowed` + `reason` (`carve_out`, `rule`, `default_allow`, `default_deny`) and the rule name. Denied → the button is dimmed: "Access rules block this Mac from {device} (rule: {name})." + **Open Access control ↗**. **[VERIFY]** the dispatcher handles `CheckTenantAccess` and the peer ID form it expects. If it cannot be called, the first connect failure shows the same text as "may block" | yes |
| The device is online | "{device} is offline." | yes |

Hub-vantage tools (hub ping, hub-relayed SSH, WebProxy via the web console)
need only the console sign-in.

---

## 9. Shared module `WantasticDevicePages` (macOS + iOS)

```
Sources/
  WantasticDevicePages/          platform-neutral (no SwiftUI views)
    DeviceAPI.swift              typed calls on ConsoleClient: WUSPService.GetDeviceState/SyncDeviceState/SendOperate…,
                                 TenantPortalService.GetTenantTopology/GetTenantLinks/GetTenantCellularTower,
                                 TenantPeerService.GetTenantPeer/Stats/PingTenantPeer(stream)/Winbox…,
                                 RouterOSService.GetOverview/ListResource, PeerService port scan (P2)
    WUSPSnapshot.swift           parse device_snapshot → path/value store (port of the web parseSnapshot)
    DeviceTabCatalog.swift       which tabs exist (port of hasFiber/hasLan/hasOsUsers/… + stale rules)
    Models/                      Interfaces, WiFi (radios, SSIDs, stations, history), Cellular, GNSS,
                                 Neighbors, OSUsers, Firewall, Routes, DNS/DHCP, RemoteAccess, RouterOS overview
    ViewModels/                  DevicePageModel (@Observable, @MainActor), per-tab view models,
                                 PingTool, TraceTool, RemoteAccessResolver (§8.3), ReachabilityCheck (§8.4),
                                 WebPortPicker, RDPFile, LaunchTargets (vnc/rdp/winbox URLs + bundle ids)
  WantasticTerminal/             §7 (SwiftTerm + swift-nio-ssh)
  WantasticDevicePagesMac/       macOS views (device page, tabs, tool sheets, terminal windows glue)
  WantasticConsole/iOS/DevicePages*.swift   iOS views
```

- All view models are platform-neutral and unit-tested with recorded
  `GetDeviceState` fixtures (taken from the web tests' fixtures where they
  exist: `WuspOverview.test.ts`, `oltPages.test.ts`, …).
- Tokens and components come from `DesignTokens.swift` (`WTIconCircle`,
  `WTSummaryTile`, `WTMiniTile`, `WTAttentionCard`, `WTStatusCapsule`,
  `WTIconRow`, `WTGetHelpButton`).
- Strings go in a new `DevicePagesCatalog.swift` in all five languages. The
  web's `consoleLocales` keys are the translation source for the WUSP field
  labels, so wording matches the web.
- **iOS device page.** An `insetGrouped` list. Header card (iOS §5.3 style)
  → a **Remote access** row of glass buttons → sections "Device" (Overview,
  Information), "Network" (Interfaces, Wi-Fi, Cellular, LAN, Firewall,
  Routes, DNS & DHCP), "Tools" (Ping, Traceroute, SSH, Web page, Winbox,
  Remote Desktop) → each pushes its tab. Tables become two-line rows.
- **iOS differences.** Screen Share: iOS has no system VNC client. Offer
  **Copy address** and open `vnc://` only if
  `UIApplication.canOpenURL` finds a handler (`LSApplicationQueriesSchemes:
  vnc`) **[VERIFY review impact]**; otherwise hide it. Remote Desktop:
  Windows App for iOS via its URL scheme (`ms-rd:` /
  `rdp://full%20address=s:…`) **[VERIFY]**, else an App Store link. Winbox:
  hidden on iOS (there is no MikroTik iOS WinBox). Web page: `SFSafariViewController`
  on the overlay URL. Traceroute from the phone: same ICMP socket approach
  **[VERIFY on iOS]**.

---

## 10. Mac sizes (additions to `DesignScale` / tokens)

| Token | Mac value | iOS value |
|---|---|---|
| Hero height | 132 | 128/144 |
| Power control | 56 pt circle; Connect capsule height 32 | 64 / 44 |
| Tile min height | 92 (104 with caption) | 88/96 |
| Icon circle: sidebar / list row / card / header | 20 / 24 / 32 / 48 | — / 30 / 36 / 56 |
| Row title / detail | `.body` 13 semibold / `.subheadline` 11 | 17 / 13 |
| Tile value | `.title` 22 rounded mono-digit | 28 |
| Content side margin | 24 | 16 |
| Section gap | 20 | 24 |
| Radii: tile / hero and card | 18 / 20 (smaller, to sit with the macOS 26 window corners) **[VERIFY visually]** | 20 / 26 |
| Hit targets | ≥ 28 pt (Mac HIG) with 44 pt where the tray has drawn rows | ≥ 44 |

Dynamic Type does not apply on macOS. Text follows the system text size
setting for sidebar rows (System Settings › Appearance › Sidebar icon size).
Type tokens map to the macOS text styles.

---

## 11. Menu bar commands and shortcuts

Installed while any app window is open (the tray works without them).

| Menu | Item | Shortcut |
|---|---|---|
| **Wantastic** | About Wantastic · Settings… · Your Data and Wantastic… · Hide/Hide Others/Show All · Quit Wantastic | — · ⌘, · — · ⌘H/⌥⌘H/— · ⌘Q |
| **File** | New SSH Session… · New Terminal Tab (terminal) · Open Device in New Window · Close Window · Close Tab (terminal) | ⇧⌘K · ⌘T · ⌥⌘O · ⌘W · ⌘W |
| **Edit** | Undo, Redo, Cut, Copy, Paste, Select All (standard) · Copy VPN Address · Find | standard · ⇧⌘C · ⌘F |
| **View** | Home · Peers · Devices · Overview · Account · Billing · ─ · Show/Hide Sidebar · Show/Hide Inspector · ─ · Refresh · ─ · Larger/Smaller/Actual Size (terminal) · Enter Full Screen | ⌘1 … ⌘6 · ⌃⌘S · ⌥⌘I · — · ⌘R · ⌘+ ⌘− ⌘0 · ⌃⌘F |
| **Connection** (new, M14) | Connect / Disconnect · Exit Node ▸ (None, candidates) · Share Local Network ✓ · Allow as Exit Node ✓ · Account ▸ (accounts, Add Account…) · Ping All Peers | ⇧⌘D (toggle) · — · — · — · — · ⇧⌘R |
| **Device** (new, enabled with a device selected) | SSH · Screen Share · Remote Desktop · Open Web Page · Open in Winbox · Ping… · Traceroute… · ─ · Next Tab / Previous Tab · Tab 1…9 · ─ · Rename… · Remove… | ⌃⌘T · ⌥⌘S · ⌥⌘R · ⌥⌘W · — · ⌥⌘P · ⌥⌘T · ⌃Tab/⌃⇧Tab · ⌥⌘1…9 · — · — |
| **Window** | Minimize · Zoom · Wantastic (main) · ─ · Show Previous/Next Tab (terminal) · Bring All to Front · (window list) | ⌘M · — · ⌘0 · ⌃⇧Tab/⌃Tab |
| **Help** | Wantastic Help (→ docs) · Privacy Policy · Open Web Console | ⌘? · — · — |

Notes:
- ⌘1…⌘6 select sidebar items (System Settings/Mail convention); ⌥⌘1…9 are
  device tabs.
- ⇧⌘D toggles the VPN. It is deliberately not a single-key shortcut, so a
  stray keystroke cannot disconnect.
- Device menu shortcuts: SSH ⌃⌘T, Screen Share ⌥⌘S, Remote Desktop ⌥⌘R
  (not ⌥⌘D, which is the system "show/hide Dock"), Web page ⌥⌘W, Ping ⌥⌘P,
  Traceroute ⌥⌘T **[VERIFY no other clash with system shortcuts]**.
- All items are `Commands`-equivalent `NSMenuItem`s with validation
  (`validateMenuItem`), and localised in the five languages.

---

## 12. States, Get help, accessibility, RTL, localisation

### 12.1 Empty, loading and error states

| Screen | Loading | Empty | Error (always with Get help) |
|---|---|---|---|
| Home | Hero "Connecting…"; tiles "—" | — | Attention card #2 (Try again + Get help); exit errors inline in the sheet |
| Peers | Skeleton rows (static with Reduce Motion) | `ContentUnavailableView` "No peers yet"; filter-empty; search-empty; disconnected → Connect | Inline banner at the list top: message + Try again + Get help |
| Devices | Redacted rows | "No devices yet" + "Add a device" (opens web console's add-device page ↗) | Inline card "Couldn't load your devices" + Try again + Get help |
| Device page | Header from the list row at once; tabs show skeleton cards | Tab with no data: "This device doesn't report {Wi-Fi}." (the tab is hidden in the strip anyway) | Card "Couldn't load this device's details" + Try again + Get help; stale banner (§5.1) |
| Tools | Progress in the sheet | — | Tool-specific text (§8.5 table) + Get help |
| Terminal | "Connecting to admin@office-gw…" in the terminal | — | Auth failed / host key changed / unsupported algorithms (§7.2) / unreachable (§8.5) + Get help |
| Console sign-in | Button spinner | — | Inline under the form + Get help (existing) |
| Settings › Accounts | "Loading…" row | "Connect to manage accounts." | Inline + Get help |
| Sidebar footer | — | — | The current most important error (Tailscale pattern). Click → Settings › Diagnostics, plus a Get help link |

The Get help link opens `WTHelp.docsURL` in the browser (`help.get` /
`common.getHelp` keys). It is never hidden by a long translation: it falls
back to the icon-only variant.

### 12.2 Accessibility

- **Contrast.** All text pairs are iOS §3 pairs. Mac surfaces are
  `windowBackgroundColor`/`controlBackgroundColor`, and these pairs must be
  re-checked on them **[VERIFY: the `textSecondary` #6C6C70 on
  `controlBackgroundColor` light]**.
- **VoiceOver.** The sidebar items read "Peers, 9 peers". Tiles are buttons
  ("Direct peers, 4"). The hero power control is a toggle "VPN". Device tab
  chips are tabs (`.isSelected` trait); remote-access buttons are "SSH to
  office-gw". Tables have column headers. The terminal is described in §7.3.
- **Keyboard.** Full Keyboard Access: everything reachable with Tab, Space
  activates, Return opens, Esc closes sheets. The focus ring is visible on
  tiles and chips.
- **Differentiate Without Color.** Every status has a symbol and a word. The
  state dot changes shape.
- **Reduce Motion.** No symbol rotation, crossfades only.
  **Reduce Transparency / Increase Contrast** follow iOS §12.2 via `wtGlass`
  and `wtTileBackground`.
- **UI-test identifiers.** Keep the iOS identifiers (`connectControl`,
  `exitNodeRow`, `exit-none`, `exit-<ip>`, `localToggle`, `offerToggle`,
  `pingAll`, `settingsDeleteAccount`, `openAccountDeletion`, deletion fields,
  `console-<section>`). New ones: `sidebar-<item>`, `device-tab-<id>`,
  `device-action-{ssh,vnc,rdp,web,winbox,ping,trace}`, `terminal-view`,
  `hostkey-trust`.

### 12.3 RTL (Arabic)

- The system mirrors the sidebar (trailing edge), the split order, the
  toolbar order and the tab strip order.
- IPs, ports, fingerprints, commands, `.rdp` contents and terminal text are
  always LTR. The terminal view is forced to `.leftToRight` (a terminal grid
  is not mirrored). Copy is plain text (no bidi marks), with the existing
  `s.ltr(...)` display rule.
- Charts keep time flowing left → right in Arabic too (Apple Charts
  convention for numeric time axes) **[VERIFY with translators]**.
- Re-shoot the `arabic-*` Mac screenshots.

### 12.4 Localisation

The five languages are en, fr, de, es and ar. New catalogs:
`MacWindowCatalog` (window, menus, toolbar, sidebar),
`DevicePagesCatalog` (tabs, fields, tools, remote access) and
`TerminalCatalog`. WUSP field labels reuse the web console's translations
(the same keys where possible). Menus use system-provided titles for the
standard items (Edit menu etc.), so they localise for free.

---

## 13. Feature map: tray and iOS → the Mac window

### 13.1 Tray (stays unchanged, plus "Open Wantastic")

| Tray item today | Stays in the tray | Also in the window |
|---|---|---|
| Connect / Disconnect toggle | yes | Toolbar VPN switch, Home hero, Connection menu ⇧⌘D |
| Exit node submenu (none, candidates, pending) | yes | Home Exit tile → sheet, Connection › Exit Node |
| VPN address (copy), latency, traffic | yes | Home › This Mac |
| Scan to log in (QR) / Log in in browser | yes | Window shows the same sign-in card when the Mac is not signed in (Home is replaced by it, as on iOS onboarding) |
| Allow this Mac as exit node; Share local network | yes | Home › Sharing, Connection menu |
| Account submenu (switch, add, QR, remove) | yes | Toolbar account switcher, Settings › Accounts, Connection › Account |
| Peers submenu (+ per-peer copy VPN/public IP) | yes; **a click on a peer now opens the window at that peer** (**M8**) | Peers |
| Ping peers + result row | yes | Peers toolbar Ping all (⌘R), Connection › Ping All Peers |
| More › details (uptime, handshake, server), copy server/public key | yes | Home › This Mac |
| More › Copy diagnostics | yes | Settings › Diagnostics, toolbar More |
| More › Firewall stealth notice | yes | Settings › Diagnostics |
| More › **Open Wantastic…** (native console window) | **Renamed "Open Wantastic"**, moved to the top of the menu under the connection rows, ⌘O inside the menu. Opens the main window (Home), or fronts it | This is the window |
| More › Web console ↗ | yes | Help › Open Web Console, sidebar web-console items |
| More › Version | yes | Settings › About |
| About › License, Source, Your data, Privacy, Terms, **Delete account…** | yes (Delete account opens the window at Console › Account when signed in; otherwise the web page, as today) | Settings › Privacy/About/Console, Console › Account |
| Quit | yes (stops the tunnel, as today) | ⌘Q |

### 13.2 iOS features → Mac

| iOS (UI_REDESIGN.md) | Mac |
|---|---|
| Home top bar: account switcher, status capsule, search, More | Toolbar (§3.4). There is no status capsule: the toolbar VPN switch and the sidebar footer carry the state |
| Hero, 4 tiles, attention card, This iPhone, Sharing, recent peers | Home (§4.1), the same models |
| Exit sheet, search sheet | Exit sheet; toolbar search replaces the content (not a sheet) |
| Bottom connection accessory (O3) | Not needed: the toolbar switch is always visible |
| Peers (filter, sections, rows, detail, ping, swipe actions, context menu) | Peers list + detail; swipe → context menu + keyboard |
| Console root dashboard, Overview, Devices, Device detail, Account, Billing, browser rows, sign-in (code, CAPTCHA, passkey, reset), `.deleted` phase | Sidebar Console items + Devices + device page; the sign-in card in the detail |
| Settings (Accounts, Console + Delete account, Privacy, Diagnostics, Language, About) | Settings window (§4.6) |
| Onboarding: declaration → sign-in → VPN permission | Declaration window (unchanged) → main window sign-in card → attention card #1 "Allow VPN configuration" |
| Deep links `wantastic://home|peers/<key>|console/account|settings/diagnostics` | Same scheme on the Mac, plus (M14) `wantastic://devices/<id>[/<tab>]` and `wantastic://ssh/<device-id>` (opens the connect sheet, never auto-connects) |
| Haptics | None on Mac (no haptic for VPN state); the trackpad alignment feedback is not used |
| "Get help" everywhere | Same |

---

## 14. Phases, gates, missing hub support

### 14.1 Notes for the lead (found while designing)

1. **The tenant `MessageValidator` allow-list is never enforced.**
   `tenantValidationConfig()` builds a validator (stored in
   `TenantProxy.validator`), but no non-test code calls `ValidateMessage`.
   `WUSPService`, `TenantPeerService`, `TenantWebSSHService` and
   `TenantNetworkService` are dispatched although they are not in
   `AllowedServices`. The real gate is the dispatcher switch plus each
   handler's permission and ownership checks. This is not caused by this
   design, but the native client will call those services, so the lead should
   know the list in `tenant_proxy.go` is documentation, not enforcement.
2. **Traceroute and on-demand speed test have no source anywhere**
   (web, hub RPCs, agent). See §6.2, §6.8.
3. **swift-nio-ssh cannot talk to RSA-only or non-AES-GCM servers.** This
   likely includes many RouterOS and dropbear devices. See §7.2 and M4.
4. **`RUNNING.md` must change with this build.** It says the app has "no
   Dock icon and no window" after the declaration. That stops being true on
   a user launch (§2.3).
5. **The native client only speaks three services today.** Phase 1 adds
   `WUSPService` (`GetDeviceState`, `SyncDeviceState`), `TenantPortalService`
   (`GetTenantTopology`, `GetTenantLinks`, `GetTenantCellularTower`), the
   `TenantPeerService.PingTenantPeer` stream and `RouterOSService.GetOverview`.

### 14.2 Phases

| Phase | Scope | Hub/agent needs |
|---|---|---|
| **1a (this build)** | Main window (§2–§4) with Home, Peers, Devices, Console Overview/Account/Billing, Settings window, menus, tray "Open Wantastic", launch/reopen/close. Device page with Overview, Interfaces, Wi-Fi (radios/SSIDs/stations), Cellular/5G, Information. Tools: Ping (Mac + hub), Traceroute (from this Mac), **native SSH terminal** (macOS windows/tabs; iOS view), Web page (direct + web-console fallback), Winbox launch, Screen Share, Remote Desktop, remote-access card with the one-shot check. `WantasticDevicePages` + `WantasticTerminal` modules; iOS device pages for the same tabs/tools | **In scope this run (the only Go):** agent `Device.WUSP_RemoteAccess` model + collectors, hub model copy + `syncDeviceStatePathGroups` + pruning allowlists (§8.2). No other hub RPC is required: row glyphs read `WUSPService.ListDeviceStates` |
| **1b** (M3) | Read-only LAN, Users, Firewall, Routes, DNS & DHCP, Links, daily speed-test result | None |
| **2** | Settings writes, Data model, Backups, RouterOS workspace, Fiber (OLT/ONU), Mesh view, Logs, Configuration, Winbox accounts, port scan, reboot/factory reset, SMS, OS user actions, hub-relayed terminal (if not in 1a), native WebProxy browser (unless M13 (b)), hub `remote_access` peer summary (row-glyph optimisation), merged Devices list (M1), terminal find | **[HUB]** snapshot download ticket for app sessions; in-console-browser deep link; **[AGENT][HUB]** device logs; **[AGENT]** `Device.IP.Diagnostics.IPPing()/TraceRoute()`; on-demand speed test (M5); Windows adapter profile (M7) |

### 14.3 Gates per phase

- Package tests on macOS: view-model fixtures, `DeviceTabCatalog` parity
  with the web rules, `RemoteAccessResolver`, `RDPFile`, `KnownHostsStore`,
  `OpenSSHKeyParser`, and that `ReachabilityCheck` never touches ports other
  than 22/5900/3389.
- Build both flavours (App Store, Direct), one at a time, with
  `-derivedDataPath /tmp/wantastic-dd-mac` (delete after).
- Manual checks: launch from /Applications opens the window; login-item
  launch does not; Dock reopen; close → menu-bar only; ⌘Q with sessions;
  Arabic; dark; Reduce Transparency; VoiceOver pass on Home, Peers and the
  device page.
- SSH matrix: macOS sshd, Ubuntu OpenSSH, Windows OpenSSH, OpenWrt dropbear,
  RouterOS v7 (record which fail → M4 evidence).
- Screen Share to a Mac and Remote Desktop to a Windows PC over the tunnel,
  both direct and relayed paths.
- Replace /Applications/Wantastic.app only as the last step.

---

## 15. Owner decisions

| # | Question | Options | Recommendation |
|---|---|---|---|
| M1 | Where Devices lives | (a) top-level next to Peers (Tailscale-like); (b) under Console as the owner's list wrote; (c) Phase 2: merge Peers + Devices into one list keyed by public key | (a) now, decide (c) after Phase 1 use |
| M2 | Settings in the sidebar | (a) footer row that opens the Settings window (plus ⌘,); (b) a full sidebar pane; (c) only ⌘, and the app menu | (a) (macOS HIG keeps Settings a separate window) |
| M3 | Phase 1 scope for read-only tabs | (a) 1a only (Overview, Interfaces, Wi-Fi, Cellular); (b) also 1b (LAN, Users, Firewall, Routes, DNS/DHCP, Links) — same RPC, more views | (b) if the build budget allows; they are read-only views on the same snapshot |
| M4 | SSH for devices swift-nio-ssh can't negotiate with | (a) hub-relayed SwiftTerm session (existing hub WebSSH + `ssh_stream` frames) in Phase 1; (b) the same in Phase 2, Phase 1 shows "Copy ssh command"; (c) add a second SSH library with RSA/CTR | (a): RouterOS is a core device type, and the hub path already exists |
| M5 | Speed test | (a) daily agent result only (read-only, today); (b) add an on-demand `Operate` on the agent (user-clicked, never timed) | (a) for now; (b) needs agent + bandwidth policy |
| M6 | ⌘Q behaviour | (a) as today: quit stops the VPN; (b) Tailscale-style alert "Quit completely / Keep running in the menu bar" | (b) only from the window's ⌘Q; the tray Quit stays (a) |
| M7 | Windows RDP firewall profile | (a) report `Listening` only; (b) also report the Wantastic adapter's network category so the UI can say "RDP is blocked by Windows Firewall on this network" | (b), read-only, in the same object |
| M8 | Tray peer click | (a) unchanged (submenu with copy rows); (b) clicking the peer's row opens the window at that peer, copy rows stay | (b) |
| M9 | Opening the window at launch | (a) always on user launch; (b) only on first run, then a "Show the window when Wantastic opens" setting (default on) | (b), default on |
| M10 | Saved SSH passwords | (a) allow "Save in Keychain" (opt-in per connection); (b) keys only, never store passwords | (a), off by default |
| M11 | Peers layout | (a) `Table` + detail inspector, as the brief asks (§4.2); (b) iOS-style two-line list + detail column | (a) |
| M12 | Settings | (a) hosted Settings window that looks and acts like a Settings scene (⌘,, toolbar tabs) inside today's AppKit lifecycle (§2.1); (b) move to a SwiftUI `App` + `NSApplicationDelegateAdaptor` and a real `Settings` scene | (a) on the macOS 14 target; (b) once the target is 15+ |
| M13 | WebProxy in Phase 1 | (a) direct browser open over the tunnel + web-console fallback now, native WebProxy browser in Phase 2 (§6.4); (b) native WebProxy browser (Swift wpmux client + `WKURLSchemeHandler`) in Phase 1 | (a): direct open covers every device this Mac can reach; (b) is a large stream client |
| M14 | Extras not in the brief | Each one in or out: Open-at-login toggle in Settings › General; "Fastest" row in the exit sheet; Dock badge for attention cards; a **Connection** menu in the menu bar; new deep links `wantastic://devices/…` and `wantastic://ssh/…`; tray peer click (M8) | Keep the Connection menu and the deep links (keyboard reach, tray → window routing); the rest only if the owner wants them |
