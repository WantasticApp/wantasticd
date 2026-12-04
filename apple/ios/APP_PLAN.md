# Wantastic for iPhone and iPad: app plan

Status: plan, 4 Dec 2026. Nothing in this document is built yet. Author: iOS
architect / product design. Readers: the lead and the iOS team (section 11).

Read with: `apple/ios/README.md` (core build, memory budget, owner setup),
`apple/CONTRACT.md` (extension rules), `docs/embed-core-contract.md` (the
`wt_*` interface, ops, events), `docs/native-console-plan.md` (console
protocol, sign-in, deletion), `apple/project.yml`, `apple/RUNNING.md`.

---

## 0. One-paragraph summary

A SwiftUI app (`app.wantastic.ios`) with four tabs, **Home**, **Peers**,
**Console**, **Settings**, plus an `NEPacketTunnelProvider` app extension
(`app.wantastic.ios.tunnel`) that runs the same Go core as the Mac
(`apple/core/Wantastic.xcframework`, iOS memory budget). The extension is
the existing `WantasticTunnel.PacketTunnelProvider`, unchanged in substance;
the app reuses `WantasticControl` (tunnel control, claim sign-in),
`WantasticConsole`'s stores/session/API (new iOS views), and the pure parts
of `WantasticTray` (status derivation, exit-node menu, five-language strings,
the data declaration text). First run is: data declaration (5.4) → sign in
through the console in an `ASWebAuthenticationSession` while the core's
`claim.wait` waits → VPN permission → connected. Phase 1 builds for a
generic iOS device with `CODE_SIGNING_ALLOWED=NO` until the owner creates
the App IDs and profiles.

---

## 1. Product principles

The bar is Apple's own utilities (Settings › VPN, Find My, Home) and
Tailscale's iOS app; the difference is what Wantastic adds: direct/relay
paths, exit node use, local access, ping, multiple accounts, and a native
console with in-app account deletion.

1. **One glance, one tap.** Home answers "am I connected, as what IP,
   through what" and connects with one tap. Everything else is one level
   down.
2. **System look, no custom chrome.** SwiftUI standard containers
   (`TabView`, `NavigationStack`/`NavigationSplitView`, `List`, `Form`),
   SF Symbols, system colors and materials, large titles, Dynamic Type at
   every size, dark mode, `ContentUnavailableView` for empty states,
   `.refreshable`, `.searchable`, swipe actions, context menus,
   `ShareLink`, `.sensoryFeedback` on connect/disconnect.
3. **State is never color only.** Every status is a symbol plus words
   ("Direct", "Relay", "Connected", "No internet · reconnecting").
4. **Honest about the network.** Show the path each peer really uses and
   the exit node really carrying traffic, from the core's status, not from
   what was requested.
5. **Passive by default.** Nothing timed or heavy runs in the background
   (no timed scans, no speed test, no background refresh; the iOS budget
   already turns those off). Polling runs only while the app is in front.
6. **Same words as the Mac.** Five languages (en, fr, ar, es, de), the same
   keys as the tray and console catalogs; Arabic right-to-left; IPs, keys
   and units in left-to-right isolates.

---

## 2. Information architecture

```
TabView
├─ Home        house.fill               connect, status, this device, exit node, local access
├─ Peers       point.3.connected.trianglepath.dotted   the tunnel's peers, path badges, ping
├─ Console     rectangle.3.group        native console (Overview, Devices, Device, Account)
└─ Settings    gearshape                accounts, data declaration, privacy/terms, diagnostics, about
```

- **iPhone:** `TabView`, each tab its own `NavigationStack` (state kept per
  tab). Large titles.
- **iPad:** the same four tabs; on iOS 18 and later
  `.tabViewStyle(.sidebarAdaptable)` (sidebar in landscape / regular width),
  plain tabs on iOS 17. Peers and Console use `NavigationSplitView` in
  regular width (list + detail side by side). Home is a single column
  limited to a readable width (about 600 pt) and centered. All four
  orientations, Split View and Slide Over supported (no
  `UIRequiresFullScreen`). One scene (`UIApplicationSupportsMultipleScenes =
  false`) in Phase 1. Hardware keyboard: ⌘R refreshes the current list,
  ⌘F focuses search.
- **Deep links** (scheme `wantastic://`, registered now, used by widgets and
  Shortcuts later): `wantastic://home`, `wantastic://peers/<public-key>`,
  `wantastic://console/account`, `wantastic://settings/diagnostics`.

---

## 3. First run

Order is fixed by guideline 5.4 and copies the Mac (`AppDelegate`):
**declaration → sign-in → VPN permission → connected**. A pure state
machine `OnboardingStep` (section 7.3) decides the step from
`(declarationAccepted, signedIn, hasVPNConfiguration, lastPermissionDenied)`
and is unit-tested.

### 3.1 Data declaration (5.4)

- **Same text as the Mac**, by construction: the iOS app imports the
  `consent.*` keys and `DataDeclaration` (version, storage keys, URLs,
  paragraphs) from `WantasticTray` (this requires the guard change in
  section 10.1). The same `DataDeclaration.currentVersion` (2) is used, so
  a version bump shows the screen again on both platforms. Acceptance is
  stored in the iOS app's own `UserDefaults.standard` under
  `dataDeclaration.acceptedVersion` / `dataDeclaration.acceptedAt`
  (declared in `PrivacyInfo.xcprivacy` as UserDefaults CA92.1).
- **Presentation (iOS adaptation):** a `fullScreenCover` on launch with
  `.interactiveDismissDisabled()`, not a sheet that can be swiped away.
  Content in a `ScrollView`: the title `consent.title` ("Your data and
  Wantastic", large title), the three paragraphs with bold lead-ins
  (`consent.collect.lead` + `consent.collect`, `consent.traffic.lead` +
  `consent.traffic`, `consent.use.lead` + `consent.use`), the
  `consent.translation` note when the language is not English (English is
  binding), a "Read the Privacy Policy" button (`consent.policy`, opens
  `DataDeclaration.privacyPolicyURL` in an `SFSafariViewController`; the
  screen stays). Pinned at the bottom in a `safeAreaInset`: **Continue**
  (`consent.continue`, `.borderedProminent`, `.controlSize(.large)`, full
  width).
- **Declining.** iOS apps cannot quit themselves (and must not call
  `exit`). There is no Decline button: leaving the app saves nothing, and
  the screen is shown again on the next launch. The Mac's rule 4 ("closing
  quits without saving") becomes "until Continue, nothing exists".
- **Before Continue the app does not:** create a claim key, load or save a
  `NETunnelProviderManager`, open any URL other than the privacy policy,
  make any network request, or send a provider message. The console session
  is not opened either.
- **Review mode:** Settings › "Your data and Wantastic" pushes the same
  view with Done instead of Continue.

### 3.2 Sign-in (device claim)

The QR code the Mac shows is meant to be scanned by a phone; on the phone
itself the claim link is opened in the browser.

1. Screen "Sign in to Wantastic" (`login.card.title`), subtitle (iOS
   string): "Approve this iPhone in your Wantastic console." Primary button
   **Sign in with your browser**. Secondary: "Don't have an account? Create
   one at wantastic.app" (opens Safari; sign-up stays on the web).
2. On first appearance the app calls
   `SignIn.loadOrCreateKey(stateDir:hostname:)` with `hostname:
   UIDevice.current.model` ("iPhone"/"iPad"). `gethostname` (the default,
   `SignIn.localHostname()`) is not useful on iOS, and since iOS 16
   `UIDevice.current.name` also returns the generic model without the
   user-assigned-device-name entitlement. The console's claim page only
   uses `hostname` to pre-fill the name
   (`ISPApp-TunnelHub/cmd/web/portal/console/src/shared/store/deviceClaim.ts`),
   so the user names the device there.
3. The app starts `ClaimWaiter(key:stateDir:request: GoCoreEngine.shared.request)`
   on its own `Thread` (as `AppDelegate.signInIfNeeded`): `claim.wait`
   blocks for up to a minute and repeats.
4. **Sign in with your browser** opens the claim URL in
   `ASWebAuthenticationSession` with `prefersEphemeralWebBrowserSession =
   false` (so a console session already in Safari is reused and the user
   often only taps Approve), callback `.customScheme("wantastic")`. iOS
   shows its standard "Wantastic wants to use wantastic.app to sign in"
   alert first. Set a `presentationContextProvider` (the key window's
   anchor) before `start()`, or the session does not start.
5. The console's claim page never redirects to the app, so the callback
   does not fire in Phase 1. When `ClaimWaiter` returns a configuration
   the app calls `session.cancel()` itself (the sheet closes), then goes
   to 3.3. If the user closes the sheet before approving, the screen shows
   "Waiting for approval…" with **Open again**, **Open in Safari**
   (`UIApplication.open`, leaves the app), **Copy link** and **Show QR
   code** (to approve from another signed-in device, useful on an iPad).
   If the app was in the background during the approval, the waiter
   resumes on return (each `claim.wait` round is up to 60 s).
6. Portal follow-up (owner decision I-D3, not a blocker): accept
   `return_to=wantastic://claimed` on the claim route and redirect there
   after approval, so the session completes on its own.

### 3.3 VPN permission

- A short explainer screen before the system alert: symbol
  `lock.shield`, "Add the Wantastic VPN", one paragraph: iOS will ask to
  add a VPN configuration; Wantastic sends only traffic for your private
  network through it unless you choose an exit node. Button **Continue**.
- Continue → `TunnelController.connect(config:)` with the claimed config,
  which runs `SystemTunnel.load(create: true)` (`saveToPreferences`: the
  system alert "“Wantastic” Would Like to Add VPN Configurations" plus
  passcode/Face ID) and starts the tunnel with the config as the `config`
  start option. The core saves it as `config.conf`; later starts use it.
- Denied: the screen stays with "Wantastic can't connect without the VPN
  configuration." and **Try again**. The Console and Settings tabs remain
  usable.
- The local network alert ("Wantastic would like to find and connect to
  devices on your local network") can come later, at the first same-LAN
  punch or router port mapping. The explainer mentions it in one line.
  [VERIFY on device whether iOS asks for a packet tunnel provider at all;
  keep `NSLocalNetworkUsageDescription` in both bundles either way.]

---

## 4. Screens

### 4.1 Home

Single scrolling column; large title "Wantastic"; subtitle the active
account name (from `accounts`).

1. **Hero.** A large circular connect control (about 120 pt, SF Symbol
   `power`), filled with the tint when on, an animated ring while
   connecting/disconnecting, `.sensoryFeedback(.success/.warning)` on the
   result. Below it the status line from `trayHeroStatus` (the tray's pure
   function, so Mac and iPhone say the same thing): "Connected",
   "Connecting…", "Disconnected", "No internet · reconnecting…", "Using
   exit node <name>". Accessibility: a toggle named "VPN" whose value is
   the status line.
   State mapping from `TrayState` (`deriveTrayView`):

   | TrayState | Hero | Action |
   |---|---|---|
   | `connected` | filled, green check | Disconnect |
   | `exitActive` | filled, `arrow.up.right.circle` + exit name | Disconnect |
   | `noInternet` | filled, orange `exclamationmark.triangle` | Disconnect |
   | `disconnected`, `daemonDown` | outline | Connect |
   | `notSignedIn` | (Home replaced by the sign-in card) | Sign in |

   `daemonDown` means "extension not running" on iOS; `TunnelController`
   already turns that into `disconnected` through `offlineStatus()`.
2. **This device** card: name, VPN IP (monospaced, LTR isolate; tap or
   context menu → Copy), public IP is not looked up on iOS in Phase 1,
   gateway latency (one `ping` to the gateway every 5 s while Home is
   visible and connected, `latencyText`), traffic in/out (`rxBytes`,
   `txBytes`, `ByteCountFormatStyle`).
3. **Exit node** row → picker (pushed list). Rows from `deriveExitMenu`
   + `withExitLatency`: "Don't use an exit node" first, then candidates
   (name, online, path direct/relay, latency), the active one checked, an
   in-progress spinner on the chosen row until the core reports `active`.
   Choose → `exitnode.jumpto` (`ip`, `wait_ms: 5000`); none →
   `exitnode.comeback`. Errors from the reply's `error` shown inline. The
   footer explains that all internet traffic and DNS then go through that
   device.
   **Offering this iPhone as an exit node is hidden on iOS** (owner
   decision I-D1, recommended): the userspace forwarder would run in a
   50 MB extension on battery and cellular.
4. **Local access** toggle (`deriveLocalAccess`, op `localaccess`), iOS
   wording: "Share this iPhone's local network" with the footer "Lets your
   other devices reach the Wi-Fi network this iPhone is on." Pending state
   while the op runs.
5. Banners (top, dismissible only by fixing): "Allow the VPN configuration
   to connect" with **Allow** (configuration missing/denied); "Another VPN
   is active; connecting turns it off" when `NEVPNManager` shows another
   configuration connected [VERIFY the API exposes this; else omit].

### 4.2 Peers

The tunnel's own view of the network (what this device can reach and how),
distinct from Console › Devices (the account's inventory).

- Source: `status.peers` (`PeerInfo`). Polled every 2 s while the tab is
  visible and the app is active.
- `List`, `.searchable` (name or IP), sections **Active** (handshake in the
  last 3 minutes) and **Idle**; within a section sorted by name. Not
  "Online/Offline": WireGuard handshakes only when there is traffic, so an
  old handshake means idle, not unreachable (Console › Devices shows the
  hub's online state). [VERIFY whether the core keeps every peer warm with
  keepalives; if it does, the labels can say Online/Offline.]
  **Rows are keyed by `publicKey`**, never by hostname or IP (the
  `oltKeys` lesson: reported values collide).
- Row: hostname, VPN IP (monospaced), a path badge, last handshake
  relative ("2 min ago"). Badge, derived by a pure function in
  `WantasticAppModel` (section 7.3):

  | Condition | Badge | Symbol |
  |---|---|---|
  | `isP2P && p2pState == "established"` | Direct | `arrow.left.arrow.right` |
  | `p2pState == "trying"` | Connecting directly… | `arrow.triangle.2.circlepath` |
  | last ping `path == "tcp"` | Relay (TCP) | `server.rack` |
  | otherwise | Relay | `server.rack` |

  The core's `PeerInfo` JSON (`internal/device/device.go:1117`) has no
  `path` or NAT class field today, although the contract (§11) asks to keep
  them visible; core follow-up F1 (section 13) adds `path` and `nat_type`,
  then the badge reads them directly.
- Swipe actions: **Ping**, **Copy IP**. Context menu: Ping, Copy IP, Copy
  public key, Open in Console (if the console is signed in and the peer is
  in that account).
- Toolbar: **Ping all** (`ping` without `ip`, `count: 3`), results shown
  inline per row (avg ms or "no reply").
- Detail (push; split view on iPad): name, IPs, path badge with an
  explanation sentence, endpoint (the public `ip:port` when direct), P2P
  state, last handshake, traffic, **Ping** (`count: 4`, `interval_ms: 200`,
  `timeout_ms: 1000`) showing min/avg/max/loss/jitter and the path the ping
  took (`PingResult.path`), Copy IP, Copy public key.
- Disconnected: `ContentUnavailableView` "Connect to see your peers" with a
  Connect button.

### 4.3 Console

Reuses `WantasticConsole`'s `ConsoleSession`, stores (`OverviewStore`,
`DevicesStore`, `DeviceDetailStore`, `AccountStore`), `SignInModel`,
`ConsoleStrings`/`ConsoleCatalog`, and all of `WantasticConsoleAPI`. Every
existing view in `WantasticConsole` is `#if os(macOS)` (it uses `Table`,
`NSPasteboard`, `NSImage`, `NSViewRepresentable`, `navigationSubtitle`,
`onDeleteCommand`), so the iOS views are new files in
`apple/Sources/WantasticConsole/iOS/` under `#if os(iOS)`, in the same
module so they use the stores' internal API.

- **Sign-in** (`ConsoleSession.phase == .signedOut`): `Form` with email
  (`textContentType(.username)`), password (`.password`), "Keep me signed
  in" on; second factor: code field (`.oneTimeCode`, so SMS codes AutoFill)
  with "Send again" (`Send2FACode`); CAPTCHA: the SVG in a small
  `WKWebView` (`UIViewRepresentable`; `UIImage` cannot draw SVG); passkey
  second factor → "Finish signing in with your passkey in the browser"
  (native passkeys are console phase N2); passwordless accounts → "Set a
  password" (reset flow) or browser. Note under the form
  (`signin.tunnelNote`, iPhone variant): signing in here does not change
  the account this iPhone's VPN uses. Owner decision I-D2: a browser
  hand-off would remove this second sign-in.
- **Root**, compact width: a `List` of sections: a header card (account
  name, devices online/total), **Overview**, **Devices**, **Account**,
  **Billing** (status only), then a group "In the web console": Topology,
  Exit nodes, Local access, Access control (symbol `arrow.up.forward.app`,
  opens Safari). Regular width: `NavigationSplitView` with the same
  sidebar as the Mac (`ConsoleSection.allCases`).
- **Overview:** `GetTenantDashboardSummary`: devices online/total, traffic,
  fleet uptime (average of bars whose score is not -1, skipping no-data
  days), recent activity, plan as text; "This iPhone" card when this
  device's key is in the account.
- **Devices:** `List` (not `Table`) keyed by peer `id`, `.searchable`, sort
  `Menu` (name, status, last seen), `.refreshable`; row: name, status
  symbol + text, VPN IP, OS, last seen; swipe **Rename** / **Remove**
  (destructive, confirmation; the "this iPhone" confirmation when it is
  this device); context menu Copy IP, Open in browser. Live status from
  `peer_event`.
- **Device detail:** `Form` sections as on the Mac (name, status, IPs,
  endpoint/country, client type, created/last seen, traffic, notes edit,
  offline alert toggle, Ping, Rename, Remove); `subscribe_peer` while open.
  WUSP pages, Winbox, SSH, tools, backups: "Open in browser" rows.
- **Account:** profile read-only, Sign out, and **Delete account…**
  (destructive, last row) as `docs/native-console-plan.md` §7: a sheet
  with the erasure text, "Type <email> to confirm", current password unless
  passwordless, "Keep my account" / "Delete account permanently". After
  success: clear token and cache; if this iPhone's tunnel belonged to the
  account, disconnect and delete `config.conf` and
  `device-claim-key.json` (decision D7), and return to sign-in. While
  `47cefb12` is not deployed the sheet falls back to the web console's
  deletion page.
- **Billing:** plan and status only, no link (3.1.1/3.1.3).
- Clipboard through `UIPasteboard.general`; "Open in browser" through
  SwiftUI's `@Environment(\.openURL)` in the views (Safari, where the
  console cookie lives), or `ConsoleHost.open(_:)` from the session.
- Device wording: the catalog keys that say "this Mac" get iPhone and
  iPad variants (section 10.2).

### 4.4 Settings

`Form`, grouped:

1. **Accounts** (core `accounts`): list with the active one checked; tap to
   switch (`accounts.use`); swipe Rename / Remove (`accounts.rename`,
   `accounts.remove`, confirmation); **Add account** (`accounts.add`, then
   its `claim_url` opens in `ASWebAuthenticationSession` as in 3.2). These
   ops need the extension running; when disconnected the section shows the
   saved account name only, with "Connect to manage accounts".
2. **Console:** signed-in email or "Not signed in"; **Delete account…**
   (pushes Console › Account and opens the deletion sheet; if the console
   is not signed in, it first shows console sign-in, and offers the web
   console's deletion page as the alternative).
3. **Privacy:** "Your data and Wantastic" (declaration, review mode),
   Privacy Policy, Terms of Service (`SFSafariViewController`).
4. **Diagnostics:** **Copy diagnostics** and **Share diagnostics**
   (`ShareLink` with a `.txt`): app version/build, iOS version, device
   model (`utsname.machine`), `NEVPNStatus`, last tunnel error, extension
   memory (`host.memory`, section 6.4), then the core's `diagnostics` reply
   when the extension runs, else the last 500 lines of
   `wantastic-core.log` read from the App Group container. A one-line
   notice before sharing: it contains IP addresses and device names, no
   private keys (the core withholds them). "Reset VPN configuration"
   (`removeFromPreferences`, confirmation) for troubleshooting.
5. **Language:** "Change in iOS Settings" (opens
   `UIApplication.openSettingsURLString`; per-app language needs
   `CFBundleLocalizations`).
6. **About:** version and build, core version (`version` op, works in the
   app process without a session), acknowledgements (open-source licenses
   of the core's Go modules and wireguard-go), support link.

---

## 5. Architecture

```
Wantastic.app  (app.wantastic.ios)                       SwiftUI App lifecycle
  ios/App/*.swift            WantasticApp, AppModel, onboarding, Home, Peers, Settings
  WantasticAppModel (new)    pure view state: home, peers, exit picker, onboarding, diagnostics, iOS strings
  WantasticConsole           stores/session (shared) + iOS views (new, #if os(iOS))
  WantasticConsoleAPI        RPCs, Keychain session, cache
  WantasticControl           TunnelController, SystemTunnel, ClaimWaiter, SignIn
  WantasticTray (pure part)  deriveTrayView, trayHeroStatus, deriveExitMenu, deriveLocalAccess,
                             TrayStrings + Catalog, DataDeclaration
  WantasticKit               AppIdentity (new), ConsoleClient, SessionCipher, Flex
  Wantastic.xcframework      Go core, used in the app only for claim.wait,
                             config.from_claim and version
        │  NETunnelProviderSession.sendProviderMessage(JSON)  →  wt_request
        ▼
WantasticTunnel.appex  (app.wantastic.ios.tunnel)        NEPacketTunnelProvider
  TunnelExtension/PacketTunnel.swift   the same 6-line subclass as macOS
  WantasticTunnel            PacketTunnelProvider, TunnelSession, NetworkSettingsMapper,
                             NetworkPathWatcher, TunnelFileDescriptor, GoCoreEngine
  Wantastic.xcframework      the Go core (GOOS=ios, iOS budget)
        │
App Group group.app.wantastic.ios      core stateDir: config.conf, device-claim-key.json,
                                       .device-id, accounts, keys, WUSP caches,
                                       wantastic-core.log; app: console-cache/<tenant>/
```

### 5.1 The app process

- `@main struct WantasticApp: App` with one `WindowGroup`. An
  `@Observable @MainActor final class AppModel` owns: the
  `TunnelController`, the `ClaimWaiter`, the onboarding step, a lazily
  created `ConsoleSession` (`ConsoleServices.live(appVersion:)`), and the
  console's `ConsoleHost` conformance (`thisMacPublicKey` = this device's
  key, `tunnelAccountDeleted()`, `open(_:)` via `UIApplication`). It is the
  iOS twin of `AppDelegate`; keep its logic in the same order so the two
  can be read side by side.
- **Polling:** `TunnelController.startPolling()` only while
  `scenePhase == .active` and Home or Peers is visible; `stopPolling()`
  otherwise. `NEVPNStatusDidChange` keeps the status current without
  polling.
- **Go in the app:** linking the c-archive starts the Go runtime at load
  (a few MB, a few threads). Acceptable in the app process; it never runs
  the engine there (no `wt_start`). It costs about 20 MB of app size (the
  core is linked twice, app and extension); a shared dynamic framework
  holding the core is the later fix (section 13, F5).

### 5.2 The extension

Reuse `WantasticTunnel.PacketTunnelProvider` as is: `startTunnel` reads
the config option or `config.conf`, finds the utun fd
(`TunnelFileDescriptor`, the WireGuardKit method, which already avoids the
macOS-only headers), `wt_start(config, fd, stateDir)`, applies
`wt_network_settings` through `NetworkSettingsMapper`, re-applies on the
`settings` event, forwards `handleAppMessage` to `wt_request`, sends
`network.changed` from `NWPathMonitor`, `wt_stop` on stop. No protect
callback (iOS keeps the provider's own sockets out of its tunnel), no
`wt_set_tun`.

iOS additions inside `WantasticTunnel` (editable files, all small):

- **Identifiers** through `AppIdentity` (5.3) instead of the `app.wantastic.mac*` literals.
- **`network.changed` fields:** on iOS add `transport`
  (`wifi`/`cellular`/`ethernet`/`other` from `NWPath.usesInterfaceType`)
  and `metered` (`NWPath.isExpensive || isConstrained`) to the request in
  `TunnelSession.networkChangedRequest`; the contract already accepts
  them (§9). Phase 1 if trivial, else Phase 3.
- **Sleep/wake (Phase 3):** override `sleep(completionHandler:)` and
  `wake()` to send `power.changed` with `idle: true/false`, so a wake after
  more than 60 s re-keys NAT mappings (the core's wake epoch).
- **`host.memory` op (Phase 1):** answered by `TunnelSession` in Swift,
  not forwarded: `{"ok":true,"phys_footprint":…,"available":…}` from
  `task_info(TASK_VM_INFO)` and `os_proc_available_memory()` (iOS only).
  Also logged every 60 s at `.info`. This is how the Phase 1 device gate is
  measured and what Settings › Diagnostics shows.
- Not set on the manager: `includeAllNetworks` (breaks LAN P2P, local
  access and system services), `enforceRoutes`, `disconnectOnSleep` (keep
  the tunnel up while the screen is off).

### 5.3 What needs `#if os(iOS)` (or a shared identifier)

Add one file `apple/Sources/WantasticKit/AppIdentity.swift`:

```swift
public enum AppIdentity {
    #if os(iOS)
    public static let appBundleID = "app.wantastic.ios"
    public static let tunnelBundleID = "app.wantastic.ios.tunnel"
    public static let appGroup = "group.app.wantastic.ios"
    public static let platformName = "iOS"
    #else
    public static let appBundleID = "app.wantastic.mac"
    public static let tunnelBundleID = "app.wantastic.mac.tunnel"
    public static let appGroup = "group.app.wantastic.mac"
    public static let platformName = "macOS"
    #endif
    public static var keychainService: String { appBundleID + ".console" }
}
```

and point every literal at it (macOS values unchanged, so the Mac build is
byte-for-byte the same behaviour):

| File:line | Today | Change |
|---|---|---|
| `Sources/WantasticTunnel/TunnelConfiguration.swift:6` | `appGroup = "group.app.wantastic.mac"` | `AppIdentity.appGroup` |
| `Sources/WantasticControl/Messaging.swift:191` | `defaultProviderBundleID = "app.wantastic.mac.tunnel"` | `AppIdentity.tunnelBundleID` |
| `Sources/WantasticConsoleAPI/ResponseCache.swift:9` | `appGroup = "group.app.wantastic.mac"` | `AppIdentity.appGroup` |
| `Sources/WantasticConsoleAPI/SessionStore.swift:57` | `service = "app.wantastic.mac.console"` | `AppIdentity.keychainService` |
| `Sources/WantasticConsoleAPI/ConsoleEndpoints.swift:71` | `"Wantastic/… (macOS …; native)"` | `AppIdentity.platformName` |
| `Sources/WantasticTunnel/PacketTunnelProvider.swift:16`, `TunnelSession.swift:17` | `Logger(subsystem: "app.wantastic.mac.tunnel")` | `AppIdentity.tunnelBundleID` |
| `Sources/WantasticTunnel/NetworkPathWatcher.swift:167` | queue label `app.wantastic.mac.tunnel.path` | `AppIdentity.tunnelBundleID + ".path"` |
| `Sources/WantasticConsole/ConsoleSession.swift:99` | `Logger(subsystem: "app.wantastic.mac")` | `AppIdentity.appBundleID` |
| `Sources/WantasticControl/SignIn.swift:225` | `localHostname()` via `gethostname` | no change; the iOS app passes `hostname:` (3.2) |
| `Sources/WantasticConsoleAPI/SessionStore.swift:107` | `kSecUseDataProtectionKeychain` | no change (valid on iOS, the only keychain there) |

`WantasticTray` must compile for iOS so the app can import its pure part:

| File | Change |
|---|---|
| `Sources/WantasticTray/TrayMenu.swift` | whole file in `#if os(macOS)` |
| `Sources/WantasticTray/TrayRowView.swift` | whole file in `#if os(macOS)` |
| `Sources/WantasticTray/TrayAssets.swift` | whole file in `#if os(macOS)` |
| `Sources/WantasticTray/DataDeclaration.swift` | **off-limits now**: see section 10.1 |
| `Strings.swift`, `Catalog.swift`, `TrayView.swift`, `ExitMenu.swift`, `TrayRows.swift`, `FirewallStealth.swift` | none (Foundation only) |

`WantasticConsole`: existing views stay `#if os(macOS)`; new iOS views in
`Sources/WantasticConsole/iOS/` under `#if os(iOS)`; device-wording keys in
`ConsoleCatalog.swift` (section 10.2).

`WantasticControl.SystemTunnel` gets an on-demand setter (Phase 3, 5.6).

Alternative considered for the Tray split: move the pure files into a new
`WantasticPresentation` target. Cleaner name, but it moves `Catalog.swift`
and `DataDeclaration.swift`, which are being edited now. Recommended: the
guards above for Phase 1; revisit the rename after 1.0.

### 5.4 App Group container

- `TunnelConfiguration.stateDirectory()` = the container root (as macOS).
- The app reads only `config.conf` presence (`SignIn.isSignedIn`), the
  claim key (sign-in and "this device"), `wantastic-core.log` (diagnostics
  when the tunnel is down) and its own `console-cache/`. Everything else
  goes through provider messages.
- Files keep iOS's default protection class (complete until first user
  authentication), which matches when a packet tunnel can start.
- After account deletion of this device's account: remove `config.conf`
  and `device-claim-key.json`, keep the rest (D7).

### 5.5 Memory budget

The extension runs under the iOS budget built into the core
(`internal/platform/budget/ios.go`, applied by `embedcore.Start` for
`GOOS=ios`): 32 MiB Go soft limit, GOGC 50, WireGuard queues 256 and
buffers 512, no WUSP schema fill, no background refresh, no speed test,
no LAN neighbour read, 32 punch sockets. Measured on macOS: 26 MB idle,
31 MB at 50 direct peers. The assumed jetsam limit is 50 MiB.

Rules for the Swift side of the extension:

- No JSON decoding of status or diagnostics in the extension:
  `TunnelSession.request` passes the bytes through (as today).
- No caches, no images, no SwiftUI, no extra frameworks in the appex.
- `diagnostics` returns the core's last 2,000 log lines; measure its
  transient cost on device (core follow-up F3: an optional `log_lines`
  argument).
- Exit-node offering hidden (I-D1). Direct-peer cap (LRU to relay) is
  phase 2 of the README.

### 5.6 On-demand (Phase 3; designed now)

- Settings › Connection › **Connect on demand** (off by default, I-D6):
  `manager.onDemandRules = [NEOnDemandRuleConnect()]` with
  `interfaceTypeMatch = .any`, `isOnDemandEnabled = true`, save. Optional
  "Except on these Wi-Fi networks" (`NEOnDemandRuleDisconnect` with
  `ssidMatch`) later.
- A manual Disconnect while on-demand is on must first set
  `isOnDemandEnabled = false` and save, then `stopVPNTunnel()`, or iOS
  starts it again at once; Connect turns it back on. `SystemTunnel` gets
  `setOnDemand(enabled:)` and `stop()` honours it.
- Phase 1 never sets on-demand, so the current `stop()` is correct.

### 5.7 Widgets, Control Center, Shortcuts (Phase 3)

- App Intents: Connect, Disconnect, Use exit node <name>, Stop using exit
  node (Shortcuts and Siri).
- iOS 18 Control Center: a `ControlWidgetToggle` bound to the VPN state.
  [VERIFY which process may start the app's `NETunnelProviderManager`
  from a control's intent; if the widget extension cannot, the intent runs
  in the app.]
- Home Screen / Lock Screen widget: status and VPN IP from a small
  `status-snapshot.json` the app writes to the App Group on each poll
  (never the extension, to keep it lean); `WidgetCenter.reloadAllTimelines`
  on change.

### 5.8 Logging

- Subsystems `app.wantastic.ios` (app) and `app.wantastic.ios.tunnel`
  (extension) via `os.Logger`; no tokens, emails, passwords or keys
  (`privacy: .public` only for op names, states, durations).
- Device logs: Console.app on the Mac with the iPhone attached, or
  `log collect --device`; the core's own log is `wantastic-core.log` in the
  App Group container (Settings › Diagnostics reads it).

---

## 6. Exact `project.yml` additions

Generated with `cd apple && xcodegen generate` (xcodegen 2.46.0 here). No
shared schemes exist today, so Xcode auto-creates one per target
(`Wantastic`, `WantasticTunnel`, `WantasticiOS`, `WantasticTunneliOS`); keep
it that way (adding a `scheme:` to one target would stop auto-creation of
the others).

### 6.1 Changes to the existing top of the file

```yaml
options:
  bundleIdPrefix: app.wantastic
  deploymentTarget:
    macOS: "14.0"
    iOS: "17.0"                       # added
  createIntermediateGroups: true
  developmentLanguage: en
```

**Move** `LIBRARY_SEARCH_PATHS` and `OTHER_LDFLAGS` out of the project-level
`settings.base` into the two macOS targets' `settings.base`. Left at project
level, the iOS targets inherit `-lwantastic` and `$(PROJECT_DIR)/core`,
link the **macOS** `core/libwantastic.a` and fail with "building for iOS,
but linking in object file built for macOS". (`$(inherited)` at target
level would inherit them too, so overriding with `$(inherited) …` is not
enough.)

```yaml
settings:
  base:
    DEVELOPMENT_TEAM: 7R6PNABZ7H
    CODE_SIGN_STYLE: Manual
    MARKETING_VERSION: "1.0.0"
    CURRENT_PROJECT_VERSION: "1"
    SWIFT_VERSION: "6.0"
    MACOSX_DEPLOYMENT_TARGET: "14.0"
    ENABLE_HARDENED_RUNTIME: YES      # ignored for iOS targets
    DEAD_CODE_STRIPPING: YES
    ENABLE_DEBUG_DYLIB: NO
    # LIBRARY_SEARCH_PATHS and OTHER_LDFLAGS moved to Wantastic and WantasticTunnel
  configs:
    Debug:
      CODE_SIGN_IDENTITY: Apple Development
    Release:
      CODE_SIGN_IDENTITY: Apple Distribution

targets:
  Wantastic:
    # ... unchanged, plus in settings.base:
    settings:
      base:
        LIBRARY_SEARCH_PATHS: $(inherited) $(PROJECT_DIR)/core
        OTHER_LDFLAGS: $(inherited) -lwantastic -lresolv
        # ... existing keys unchanged
  WantasticTunnel:
    # ... unchanged, plus the same two keys in settings.base
```

### 6.2 New targets

```yaml
  WantasticiOS:
    type: application
    platform: iOS
    deploymentTarget: "17.0"
    sources:
      - path: ios/App
      - path: ../docs/app-store/PrivacyInfo.xcprivacy
        buildPhase: resources
    dependencies:
      - target: WantasticTunneliOS
        embed: true
        codeSign: true
      # The Go core (static, ios-arm64 + simulator slices); the app uses it
      # only for claim.wait, config.from_claim and version.
      - framework: core/Wantastic.xcframework
        embed: false
      - package: WantasticPackage
        product: WantasticAppModel
      - package: WantasticPackage
        product: WantasticConsole
      - package: WantasticPackage
        product: WantasticConsoleAPI
      - package: WantasticPackage
        product: WantasticControl
      - package: WantasticPackage
        product: WantasticKit
      - package: WantasticPackage
        product: WantasticTray
      - package: WantasticPackage
        product: WantasticTunnel
      - sdk: CoreFoundation.framework
      - sdk: Security.framework
      - sdk: NetworkExtension.framework
      - sdk: AuthenticationServices.framework
      - sdk: SafariServices.framework
      - sdk: libresolv.tbd
    info:
      path: ios/App/Info.plist
      properties:
        CFBundleDisplayName: Wantastic
        CFBundleName: Wantastic
        CFBundleDevelopmentRegion: en
        CFBundleLocalizations: [en, fr, ar, es, de]
        CFBundleShortVersionString: $(MARKETING_VERSION)
        CFBundleVersion: $(CURRENT_PROJECT_VERSION)
        LSRequiresIPhoneOS: true
        LSApplicationCategoryType: public.app-category.utilities
        UILaunchScreen: {}
        UIApplicationSceneManifest:
          UIApplicationSupportsMultipleScenes: false
        UIRequiredDeviceCapabilities: [arm64]
        UISupportedInterfaceOrientations:
          - UIInterfaceOrientationPortrait
        UISupportedInterfaceOrientations~ipad:
          - UIInterfaceOrientationPortrait
          - UIInterfaceOrientationPortraitUpsideDown
          - UIInterfaceOrientationLandscapeLeft
          - UIInterfaceOrientationLandscapeRight
        CFBundleURLTypes:
          - CFBundleURLName: app.wantastic.ios
            CFBundleURLSchemes: [wantastic]
        # WireGuard and Go's TLS: standard encryption, as the Mac app.
        ITSAppUsesNonExemptEncryption: true
        NSLocalNetworkUsageDescription: Wantastic connects directly to your other devices on this network, and asks your router to open a port for faster direct connections.
        # No UIBackgroundModes: the extension carries the tunnel (2.5.4).
    entitlements:
      path: ios/App/Wantastic.entitlements
      properties:
        com.apple.security.application-groups:
          - group.app.wantastic.ios
        com.apple.developer.networking.networkextension:
          - packet-tunnel-provider
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: app.wantastic.ios
        PRODUCT_NAME: Wantastic
        TARGETED_DEVICE_FAMILY: "1,2"
        IPHONEOS_DEPLOYMENT_TARGET: "17.0"
        SUPPORTS_MACCATALYST: NO
        SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD: NO
        SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD: NO
        ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon
        CODE_SIGN_ENTITLEMENTS: ios/App/Wantastic.entitlements
      configs:
        Debug:
          PROVISIONING_PROFILE_SPECIFIER: Wantastic iOS Development
        Release:
          PROVISIONING_PROFILE_SPECIFIER: Wantastic iOS App Store

  WantasticTunneliOS:
    type: app-extension
    platform: iOS
    deploymentTarget: "17.0"
    sources:
      # The same principal class as macOS (a subclass of
      # WantasticTunnel.PacketTunnelProvider); only plist and entitlements differ.
      - path: TunnelExtension/PacketTunnel.swift
      - path: ../docs/app-store/PrivacyInfo.xcprivacy
        buildPhase: resources
    dependencies:
      - framework: core/Wantastic.xcframework
        embed: false
      - package: WantasticPackage
        product: WantasticTunnel
      - sdk: CoreFoundation.framework
      - sdk: Security.framework
      - sdk: NetworkExtension.framework
      - sdk: libresolv.tbd
    info:
      path: ios/TunnelExtension/Info.plist
      properties:
        CFBundleDisplayName: Wantastic Tunnel
        CFBundleShortVersionString: $(MARKETING_VERSION)
        CFBundleVersion: $(CURRENT_PROJECT_VERSION)
        NSLocalNetworkUsageDescription: Wantastic connects directly to your other devices on this network, and asks your router to open a port for faster direct connections.
        NSExtension:
          NSExtensionPointIdentifier: com.apple.networkextension.packet-tunnel
          NSExtensionPrincipalClass: $(PRODUCT_MODULE_NAME).PacketTunnel
    entitlements:
      path: ios/TunnelExtension/WantasticTunnel.entitlements
      properties:
        com.apple.security.application-groups:
          - group.app.wantastic.ios
        com.apple.developer.networking.networkextension:
          - packet-tunnel-provider
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: app.wantastic.ios.tunnel
        PRODUCT_NAME: WantasticTunnel
        PRODUCT_MODULE_NAME: WantasticTunnelExtension
        TARGETED_DEVICE_FAMILY: "1,2"
        IPHONEOS_DEPLOYMENT_TARGET: "17.0"
        APPLICATION_EXTENSION_API_ONLY: YES
        CODE_SIGN_ENTITLEMENTS: ios/TunnelExtension/WantasticTunnel.entitlements
        SKIP_INSTALL: YES
      configs:
        Debug:
          PROVISIONING_PROFILE_SPECIFIER: Wantastic Tunnel iOS Development
        Release:
          PROVISIONING_PROFILE_SPECIFIER: Wantastic Tunnel iOS App Store
```

Notes:

- iOS entitlements are **not** the macOS ones: no
  `com.apple.security.app-sandbox`, `network.client` or `network.server`
  (macOS sandbox keys). The Network Extensions value is
  `packet-tunnel-provider` on iOS for both development and App Store.
  `com.apple.developer.networking.multicast` is not requested (only if
  UPnP/SSDP from the extension is wanted; Apple reviews the request).
- No `SystemConfiguration` for iOS: the core links only libSystem,
  CoreFoundation, Security and libresolv (README §2).
- The xcframework's static library is linked by Xcode from the slice
  matching the destination; nothing is embedded.
- `ios/App/Assets.xcassets/AppIcon.appiconset` is a new single-size iOS
  icon (1024×1024, "universal" iOS idiom). The macOS `icon_1024.png` has an
  alpha channel; iOS icons must be opaque, so the iOS icon is the same
  artwork flattened onto its background colour. Also add `AccentColor`.
- "Designed for iPad/iPhone on Mac" is off (`SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD: NO`)
  because a real Mac app exists; also untick it in App Store Connect.
- With `CODE_SIGNING_ALLOWED=NO` the entitlements and profiles are not
  used, so Phase 1 builds now; the manual signing settings are ready for
  when the owner's profiles exist (names above; README §4 lists the
  developer.apple.com steps).

### 6.3 `Package.swift` addition

```swift
.library(name: "WantasticAppModel", targets: ["WantasticAppModel"]),
...
.target(name: "WantasticAppModel", dependencies: ["WantasticControl", "WantasticTray", "WantasticKit"]),
.testTarget(name: "WantasticAppModelTests", dependencies: ["WantasticAppModel"]),
```

Foundation-only, so `swift test` on the Mac runs its tests.

---

## 7. Code layout and pure logic

### 7.1 New directories

```
apple/ios/App/
  WantasticApp.swift          @main, WindowGroup, scenePhase → polling
  AppModel.swift              owns TunnelController, ClaimWaiter, ConsoleSession; ConsoleHost
  Onboarding/                 DeclarationView, SignInView (ASWebAuthenticationSession), VPNPermissionView
  Home/                       HomeView, ConnectButton, ThisDeviceCard, ExitNodePicker, LocalAccessRow
  Peers/                      PeersView, PeerRow, PeerDetailView
  Settings/                   SettingsView, AccountsSection, DiagnosticsView, AboutView
  Support/                    SafariView, Clipboard, QRCodeView (CoreImage)
  Assets.xcassets/            AppIcon (iOS), AccentColor
  Info.plist, Wantastic.entitlements           (generated by xcodegen from project.yml)
apple/ios/TunnelExtension/
  Info.plist, WantasticTunnel.entitlements     (generated by xcodegen)
apple/Sources/WantasticAppModel/              pure state (7.3) and IOSStrings
apple/Sources/WantasticConsole/iOS/           ConsoleTabRoot, SignInScreen, OverviewScreen,
                                              DevicesScreen, DeviceDetailScreen, AccountScreen,
                                              DeleteAccountSheet, CaptchaWebView
apple/Tests/WantasticAppModelTests/
```

### 7.2 Strings

- Tray and console text come from `TrayStrings`/`ConsoleStrings` as on the
  Mac. iOS-only text and the few tray strings that are wrong on a phone
  live in `IOSStrings` (`WantasticAppModel/IOSCatalog.swift`, five
  languages), which falls back to `TrayStrings`. Overrides needed:
  `details.allow.vpn` ("click" → "tap"), `details.start` (the hint
  `tunnelStartHint` is "System Settings › VPN › Wantastic" on the Mac;
  iOS: "Settings › VPN"), `login.card.subtitle` ("Scan with your phone…" is
  wrong on the phone), `local.title`/`local.tooltip` (iPhone wording),
  onboarding and Peers strings. A parity test checks every key in all five
  languages (like `CatalogParityTests`).
- Language: `resolveLanguage` (Strings.swift) reads the system language
  list; with `CFBundleLocalizations` declared, iOS's per-app language
  choice applies. [VERIFY that `Locale.preferredLanguages` reflects the
  per-app choice; else read `Bundle.main.preferredLocalizations`.]

### 7.3 `WantasticAppModel` (pure, unit-tested on macOS)

| Type / function | Input | Output |
|---|---|---|
| `OnboardingStep.next(...)` | declaration accepted, signed in, VPN configuration present, permission denied | `.declaration`, `.signIn`, `.vpnPermission`, `.ready` |
| `HomeViewState.derive(status, latency, tunnelStatus, strings)` | `StatusResponse?`, `GatewayLatency`, `TunnelStatus` | hero (symbol, title, tone, action), this-device rows, exit row, local-access row (wraps `deriveTrayView`, `trayHeroStatus`, `deriveExitMenu`, `deriveLocalAccess`) |
| `PeerPath.of(peer, lastPing)` | `PeerInfo`, `PingResult?` | `.direct`, `.connecting`, `.relay`, `.relayTCP` |
| `PeerList.sections(peers, query, now)` | peers, search text | Online/Offline sections keyed by `publicKey` |
| `DiagnosticsReport.build(...)` | app info, `NEVPNStatus`, memory, core reply or log tail | text; asserts no `private_key` / `PrivateKey` field and no 44-char base64 private key next to "private" |
| `IOSStrings` | key, language | text with fallback |

Tests cover: every TrayState → hero mapping; exit picker (none / pending /
active / offline candidate / unsupported core); badge table of 4.2; peer
keying stable when two peers share a hostname or IP; onboarding order
(declaration always first); diagnostics redaction; string parity.

---

## 8. App Review specifics

| Guideline | What the app does | Where |
|---|---|---|
| **5.4 VPN apps** | `NEVPNManager`/`NETunnelProviderManager` only; published by Wantastic LLC (organization team 7R6PNABZ7H); the data declaration screen before any use (3.1), same text as the Mac (version 2); no data sold or disclosed; privacy policy linked in the app and in App Store Connect | 3.1, 4.4 |
| **4.8 Login services** | Not triggered: device sign-in is the account's own console login, console sign-in is email + password + second factor; no third-party or social login was found in the console (`Login`, `AccountChooser`, `Register`). [VERIFY the claim page reached in `ASWebAuthenticationSession` shows no Auth0 social connection; if it ever does, Sign in with Apple (or an equivalent meeting 4.8) becomes required.] | 3.2, 4.3 |
| **2.5.4 Background** | No `UIBackgroundModes`. The tunnel runs in the extension, which iOS keeps alive while the VPN is on; the app does nothing in the background (claim waits pause and resume) | 5.1, 6.2 |
| **5.1.1(v) Account deletion** | In the app: Console › Account › Delete account, also reachable from Settings › Delete account; no support contact needed. Until `47cefb12` (hub + portal) is deployed, the sheet opens the web console's deletion page directly (allowed: a direct link to the deletion page) | 4.3, 4.4 |
| **5.1.1(i), 5.1.2 Privacy** | Privacy policy and terms in Settings; the privacy label matches the Mac's; `PrivacyInfo.xcprivacy` in both bundles | 4.4, 10.3 |
| **2.3 Accurate metadata** | Screenshots from the real app on a real device (iPhone 6.9" and iPad 13"), connected to a demo network; description lists only what the iOS app does (it does list "Allow this iPhone as exit node", I-D1 in section 14; no Ask AI); no claims the app cannot back | 10.3 |
| **2.5.5 IPv6** | Reviewers test on IPv6-only NAT64. The core dials the hub through the NAT64 prefix (`internal/device/nat64.go`). Test with the Mac's "Create NAT64 Network" sharing (RUNNING.md) with the iPhone joined to it | Phase 1 device gate |
| **3.1.1 / 3.1.3** | No purchases in the app, no link or call to action to buy; Billing shows status only. Risk: "Open in browser" rows lead to web console pages that show upgrade buttons (I-D4) | 4.3 |
| **2.5.1 / 2.5.2** | Public APIs only (`TunnelFileDescriptor` uses `getpeername`/`getsockopt`, as WireGuard's App Store apps); the Go core is compiled in, no downloaded code, no self-update in embedded mode | 5.2 |
| **Export compliance** | `ITSAppUsesNonExemptEncryption = YES` as the Mac (standard encryption; same documentation) | 6.2 |

Review notes (to add to `docs/app-store/review-notes.md`, owned by
another engineer, section 10.3): a demo account with console credentials
(reviewers sign the iPhone in by logging into the web console in the
sign-in sheet and approving it), a second throwaway account for testing
deletion, the order of system prompts, and that the app is VPN-only for
the account's private network unless an exit node is chosen.

---

## 9. Phase 1, precisely

Phase 1 = the README's phase 1, built so it compiles and links now without
signing; the device gates wait for the owner's App IDs/profiles.

### 9.1 In scope

1. **Build plumbing:** `project.yml` changes of section 6 (two new targets,
   linker settings moved), `Package.swift` target `WantasticAppModel`,
   `AppIdentity` and the identifier changes of 5.3, the three Tray file
   guards, iOS app icon, generated Info.plists/entitlements.
2. **Extension:** `WantasticTunneliOS` from the existing
   `TunnelExtension/PacketTunnel.swift` + `WantasticTunnel`, linked with
   `Wantastic.xcframework`; `host.memory` op; `network.changed` with
   `transport`/`metered` if trivial.
3. **App shell:** `WantasticApp`, `AppModel`, `TabView` with Home, Peers,
   Console, Settings; scene-phase polling.
4. **First run:** data declaration (3.1), claim sign-in with
   `ASWebAuthenticationSession` + `ClaimWaiter` and fallbacks (3.2), VPN
   permission explainer and first connect (3.3).
5. **Home** (4.1): connect control, status, this device (VPN IP, latency,
   traffic), exit node picker (use only), local access toggle, banners.
6. **Peers** (4.2): list, sections, search, badges, ping (row, all,
   detail), copy.
7. **Console tab** (4.3): iOS views over the existing session/stores:
   sign-in (password, code, CAPTCHA; passkey → browser), Overview,
   Devices, Device detail, Account with Delete account and the tunnel
   teardown, Billing status; device-wording keys.
8. **Settings** (4.4): accounts (list/switch/rename/remove/add),
   Delete account entry, declaration review, privacy, terms, diagnostics
   copy/share, reset VPN configuration, language, about.
9. **Tests:** `WantasticAppModelTests` (7.3); existing package tests stay
   green; console store tests unchanged.

### 9.2 Out of Phase 1

On-demand (5.6), sleep/wake `power.changed`, widgets/Control
Center/Shortcuts (5.7), direct-peer cap, native
passkeys, console phases N2–N10 (security settings, exit nodes and local
access of other devices, access control, topology, WUSP pages, add device,
team, billing history), iPad multi-window, the portal claim redirect, a
shared core framework.

### 9.3 Gates (run one build at a time; nothing contacts production)

Environment for every Go/Xcode step: `GOFLAGS=-p=4`,
`GOMODCACHE=$HOME/go/pkg/mod-user`,
`GOCACHE=/Users/kimo/.claude/jobs/3552ca38/tmp/gocache-ios`.

```sh
# 1. Core (exists today; rebuild only after Go changes)
make ios-core                                   # apple/core/Wantastic.xcframework

# 2. Package tests on macOS
cd apple && swift test                          # or: make -C apple test

# 3. (No separate package-for-iOS build: apple/ also holds Wantastic.xcodeproj,
#    which xcodebuild picks over Package.swift. Gate 4 compiles every package
#    product for iOS, because WantasticiOS links all seven of them.)

# 4. The iOS app + extension, unsigned
xcodegen generate
xcodebuild -project Wantastic.xcodeproj -scheme WantasticiOS -configuration Debug \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO \
  -derivedDataPath /tmp/wantastic-dd-ios build
A=/tmp/wantastic-dd-ios/Build/Products/Debug-iphoneos/Wantastic.app
test -d "$A/PlugIns/WantasticTunnel.appex"
nm "$A/PlugIns/WantasticTunnel.appex/WantasticTunnel" | grep -q ' T _wt_start'
otool -l "$A/Wantastic" | grep -A4 LC_BUILD_VERSION      # platform 2, minos 17.0
plutil -p "$A/Info.plist" | grep -E 'NSLocalNetworkUsageDescription|ITSAppUsesNonExemptEncryption|CFBundleLocalizations'
plutil -p "$A/PlugIns/WantasticTunnel.appex/Info.plist" | grep -A3 NSExtension
test -f "$A/PrivacyInfo.xcprivacy" && test -f "$A/PlugIns/WantasticTunnel.appex/PrivacyInfo.xcprivacy"
du -sh "$A" "$A/PlugIns/WantasticTunnel.appex"           # record sizes

# 5. The macOS app still builds after the project.yml change (compile check only)
xcodebuild -project Wantastic.xcodeproj -scheme Wantastic -configuration Debug \
  CODE_SIGNING_ALLOWED=NO -derivedDataPath /tmp/wantastic-dd-ios build

# 6. Clean up
rm -rf /tmp/wantastic-dd-ios /Users/kimo/.claude/jobs/3552ca38/tmp/gocache-ios
```

Never copy anything to, quit or replace `/Applications/Wantastic.app`. No
Simulator runtime is installed and none is downloaded; a packet tunnel
cannot run in the Simulator anyway.

**Blocked on the owner** (README §4: App IDs `app.wantastic.ios`,
`app.wantastic.ios.tunnel`, App Group `group.app.wantastic.ios`, test
device UDID, four profiles named as in 6.2, Developer Mode on the phone):

- connects on a real iPhone; declaration → claim → VPN prompt order holds;
- extension `phys_footprint` under 40 MB idle with 20 peers (`host.memory`
  and the Xcode memory gauge);
- no subprocess or out-of-container write in device logs (the
  `TestEmbeddedRunsNoCommands` audit on device);
- NAT64 (2.5.5) and Wi-Fi ↔ cellular moves reconnect without user action;
- console sign-in and account deletion against **staging or a local
  portal** (never production).

---

## 10. Changes needed in files owned by others (do not edit; for the lead)

### 10.1 `apple/Sources/WantasticTray/DataDeclaration.swift`

So the iOS app shows the same declaration from the same source:

1. Wrap `import AppKit` and the whole `DataDeclarationWindow` class in
   `#if os(macOS)` … `#endif`. The `DataDeclaration` enum (version,
   keys, URLs, `isAccepted`, `recordAcceptance`) stays outside the guard.
2. Make `DataDeclaration.paragraphs(_:)` `public` (it is internal today),
   so iOS renders exactly the Mac's paragraph list and order.

No text change. `Catalog.swift` needs **no** change in Phase 1 (iOS-only
wording lives in `IOSStrings`).

### 10.2 `apple/Sources/WantasticConsole/ConsoleCatalog.swift` (not off-limits; noted for the console owner)

Keys saying "this Mac" need iPhone and iPad variants in all five languages
(French elides: "cet iPhone", "cet iPad", so a `{device}` placeholder does
not work): `signin.tunnelNote`, `overview.thisMac`, `overview.thisMacOther`,
`overview.thisMacShow`, `devices.removeThisMacTitle`,
`devices.removeThisMacBody`, `devices.removeThisMacConfirm`,
`devices.thisMac`, `account.signOutNote`, `accountDelete.doneMac`. Add
`.iphone` / `.ipad` suffixed keys and a `ConsoleStrings` device kind that
picks them, falling back to the Mac key.

### 10.3 `docs/app-store/*`

- `PrivacyInfo.xcprivacy`: check it covers the required-reason API
  categories iOS enforces for both bundles: System boot time (35F9.1; Go's
  runtime clock), File timestamp (C617.1 / 0A2A.1; `stat` in the Go
  runtime and core), Disk space if any `statfs` is reached, UserDefaults
  (CA92.1, the declaration acceptance). Same collected-data answers as the
  Mac.
- `review-notes.md`: an iOS section (demo account and throwaway deletion
  account, sign-in steps through the web sheet, prompt order) and one
  sentence on the exit-node offer (I-D1): "Off until the user turns it on. When the user
  turns it on, other devices in the user's own private network may send
  their internet traffic through this iPhone; the footer states the battery,
  mobile data and memory cost. Nothing is shared with other users or
  third parties." (Guidelines 2.4.2 and 5.4 are the risk.)
- `listing.md`, `screenshots.md`: iOS description and iPhone/iPad
  screenshot list (2.3).
- `vpn-consent-screen.md`: an iOS section (full-screen cover, no Decline,
  nothing before Continue).
- `checklist.md`: iOS items (App IDs, App Group, profiles, "Designed for
  iPad on Mac" off, NAT64 test).

### 10.4 Others

- `apple/Sources/WantasticTunnel/NetworkSettingsMapper.swift`: no change
  expected (the `NEIPv4Settings`/`NEIPv6Settings`/`NEDNSSettings` API is the
  same on iOS); the gate-4 build confirms it compiles for iOS.
- `internal/agent/usp.go`: no change.

---

## 11. The team and how it works

Small team, non-overlapping paths (CONTRACT.md rule: touch only your own
paths). Only the lead touches git (read-only git is fine for everyone).

| Role | Owns | Delivers |
|---|---|---|
| **Lead** | git, `apple/ios/README.md`, `apple/CONTRACT.md`, coordination with the owner of the off-limits files | integration, commits, section 10 requests |
| **A: platform & build** | `apple/project.yml`, `apple/Package.swift`, `apple/ios/TunnelExtension/`, `apple/ios/App/Assets.xcassets`, `WantasticKit/AppIdentity.swift` + the 5.3 identifier edits, the three Tray guards, `WantasticTunnel` iOS additions (`host.memory`, `network.changed` fields) | gates 2, 4, 5 green, sizes recorded |
| **B: app** | `apple/ios/App/*.swift` (except assets), `apple/Sources/WantasticAppModel/`, `apple/Tests/WantasticAppModelTests/` | onboarding, Home, Peers, Settings, iOS strings, pure-state tests |
| **C: console** | `apple/Sources/WantasticConsole/iOS/`, the device-variant keys in `ConsoleCatalog.swift` / `ConsoleStrings.swift` | Console tab, deletion sheet, iOS console tests where pure |
| **Architect** (this document) | `apple/ios/APP_PLAN.md` | reviews against this plan |

Rules for everyone: never contact production (staging or a local portal
for console checks); don't touch `~/wantasticmesh` or
`internal/wusp/*wantasticmesh*`; don't edit the off-limits files
(`NetworkSettingsMapper.swift`, `Catalog.swift`, `DataDeclaration.swift`,
`internal/agent/usp.go`, `docs/app-store/*`), describe needed changes in
the report; one build at a time on this 16 GB Mac (`GOFLAGS=-p=4`), derived
data in `/tmp/wantastic-dd-ios`, deleted after, the Go cache deleted after;
don't quit or replace `/Applications/Wantastic.app`; no commit trailers.
Order: A first (targets compile empty), then B and C in parallel.

---

## 12. Later phases (aligned with apple/ios/README.md §5)

| Phase | Adds |
|---|---|
| 2 | Direct-peer cap (LRU to relay), lazy WUSP registry, on-device soak (1 h, 50 peers, under 45 MB); console N2/N3 on iOS (security settings, native passkeys with Associated Domains `webcredentials:console.wantastic.app`, exit nodes and local access of other devices); core `path`/`nat_type` in status |
| 3 | On-demand (5.6), sleep/wake `power.changed`, `network.changed` transport fields if not done, App Intents, Control Center toggle, widgets, iPad polish (multi-window), TestFlight |
| 4 | App Store submission (section 8, 10.3) |

---

## 13. Follow-ups, risks and owner decisions

Core and server follow-ups (not needed for Phase 1 to build):

- **F1** `PeerInfo` JSON (`internal/device/device.go:1117`) lacks `path`
  (direct/relay/tcp) and `nat_type`, which the contract (§11) says the UI
  shows. Add them; the Swift model (`WantasticControl/Models.swift`)
  decodes them with defaults.
- **F2** Portal: `return_to=wantastic://claimed` on the claim route
  (I-D3).
- **F3** Core: `diagnostics` with an optional `log_lines` cap for the iOS
  extension's memory.
- **F4** Core: `accounts.add` names the device with `os.Hostname()`
  (`internal/agent/api_accounts.go:94`), likely "localhost" or a generic
  name on iOS. [VERIFY on device; if so, take a `hostname` argument from
  the app.]
- **F5** App size: the core is linked into both the app and the extension
  (about 20 MB each). Later: one dynamic framework embedded in the app and
  used by the extension through `@rpath`.

Risks:

- **R1** The 50 MiB extension limit is from Apple's forums, not documented;
  measure on a device before shipping (README §3).
- **R2** `TunnelFileDescriptor` relies on finding the utun fd, as
  WireGuard's App Store apps do; if a future iOS hides it, the core would
  need a `packetFlow` bridge (large change). Check on each new iOS major.
- **R3** Local network privacy for the extension on iOS (3.3) and per-app
  language (7.2) are marked VERIFY.
- **R4** 3.1.1: browser links from the Console tab reach pages with
  upgrade buttons (I-D4).

Owner decisions:

- **I-D1** Hide "Allow this device as exit node" on iOS (recommended).
- **I-D2** Console sign-in on iOS: separate email/password (Phase 1, as on
  the Mac) or a browser hand-off endpoint that also signs the console in
  from the claim sheet (one sign-in; needs a portal change; overlaps D1/D2
  of the console plan).
- **I-D3** Portal claim redirect to the app (F2).
- **I-D4** Keep "Open in browser" rows for unbuilt console sections in the
  iOS 1.0 build, or hide them (removes the 3.1.1 risk), or have the portal
  hide purchase calls to action for in-app visits.
- **I-D5** Ship the Console tab in iOS 1.0 (recommended: it carries in-app
  account deletion).
- **I-D6** Connect on demand: default off (recommended), Phase 3.
- **I-D7** Device name at claim: model name pre-filled and renamed in the
  console (recommended), or ask in the app before opening the sheet.
- **I-D8** iOS app not offered on Apple silicon Macs (recommended; the Mac
  app exists).

---

## 14. Owner decisions of 4 Dec 2026 and the Phase 1 build

These override the recommendations above where they differ.

- **I-D1 kept:** "Allow this iPhone/iPad as exit node" is on Home (the
  tray's `exitnode.offer`, the core's userspace forwarder; nothing in
  the iOS budget turns it off). Cost, stated in the row's footer: battery,
  mobile data and extension memory (each forwarded flow and its buffers live
  inside the 50 MiB extension; under heavy use the system may restart the
  VPN). Measure it in the device gate with `host.memory` while another
  device uses this one as its exit. App Store text (10.3) must then list
  the exit-node offer for iOS too.
- **I-D2 one sign-in:** the claim link carries a PKCE hand-off request;
  the portal contract is `docs/app-console-handoff.md` (portal side not
  built yet). Until it exists the Console tab falls back to its own
  sign-in.
- **I-D4:** every console URL the apps open carries `client=app-ios` /
  `client=app-mac` (`WantasticKit.ConsoleLink`, per
  ISPApp-TunnelHub `docs/app-sessions.md`), Mac included.
- Other I-D items: the recommended option (I-D3 portal redirect is the
  hand-off's `return_to`; I-D5 Console tab ships; I-D6 on-demand off,
  Phase 3; I-D7 model name pre-filled; I-D8 not on Apple silicon Macs).
- Paths: the app is `apple/ios/App/`; the extension's generated plist and
  entitlements are in `apple/TunnelExtensioniOS/` (the extension's source
  is still `apple/TunnelExtension/PacketTunnel.swift`).
- **Core follow-up F6 (fixed):**
  in embedded mode the engine already plans for darwin (`exitHost().OS`),
  so `UseExitNode` and the offer passed on iOS; only `ExitStatus` read
  `runtime.GOOS` ("ios") for `ClientSupported` and `DetectBackend`. It now
  uses the engine's OS (`exitSupport`, test
  `TestExitStatusFollowsEngineOS`). The local
  `apple/core/Wantastic.xcframework` was rebuilt from HEAD 5573280 plus this
  change (version `v1.0.100-21-g5573280-exitstatus`, without the uncommitted
  wantasticmesh work); any other checkout needs `make ios-core`. With an
  older core the offer footer says "Exit nodes are not available on this
  iPhone right now." in the app's language (not the core's English reason)
  and the picker says the same.
- **Review follow-ups (4 Dec 2026):** the iOS state directory (App Group
  container) is excluded from backups (`TunnelConfiguration.stateDirectory`);
  copies carry no bidi marks (`IOSStrings.plain`, `CopyableRow` value vs
  display); the Local Network purpose string is localized
  (`ios/App/<lang>.lproj`, `TunnelExtensioniOS/Localized/<lang>.lproj`);
  the hand-off's sheet closing is `HandoffFlow` (waits for the callback
  only once the portal redirects); the hand-off contract now requires an
  https callback, a consent line and re-authentication for destructive
  operations (`docs/app-console-handoff.md`, security requirement).
- Not in this build: `network.changed` `transport`/`metered` (moved to
  Phase 3), a support link (no console route exists).
