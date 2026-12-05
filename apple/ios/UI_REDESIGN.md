# Wantastic for iPhone and iPad: UI/UX redesign (iOS 27 design language)

Status: design proposal for the owner. No code has been changed. This
document replaces the visual and layout parts of `APP_PLAN.md` §2 and §4. The
behaviour in those sections (ops, polling, state machines, App Review rules)
still applies unless this document says otherwise.

Reference: Apple's iOS 27 Reminders home screen. It has a floating glass top
bar, a 2×2 grid of gradient summary tiles (symbol top-left, large count
top-right, label bottom-left), one inset card that explains something with a
single full-width capsule button, and inset rounded list rows with coloured
circular icons. The current app was compared from
`~/Desktop/wantastic-signing/screenshots-ios/light-{1-home,2-peers,3-console,4-settings}.png`
(iPhone SE, 375×667 pt).

---

## 0. What is wrong today (from the screenshots)

1. **Home is one control and a form.** On SE the power circle (120 pt
   plus halo, `DesignScale.heroDiameter`), its status and the Disconnect line
   take the top ~40% of the screen. Under them is a plain `Form` (VPN
   address, latency, traffic, exit node, two toggles), so nothing about the
   *network* is visible. The exit-node offer row is below the fold.
2. **No hierarchy, no colour.** Every screen is grey grouped rows with blue
   or black text. The only colour is the green circle. Peers, Console and
   Settings look the same as each other and as a stock Settings page.
3. **Peers rows are three lines tall and hard to scan.** Name, IP, path
   symbol and handshake are stacked. The "Direct" text is `Color.green`
   (`PeerRow`, `PeersView.swift:186`), which is about 2.2:1 on white in light
   mode, far below AA. Six peers fill the SE screen.
4. **Console is a menu, not a dashboard.** The account card shows "6 of 8
   online" in grey text. The overview numbers (devices, traffic, uptime, plan)
   are one level deeper.
5. **Settings is a list of blue text links.** It has no icons. Account rows
   use light blue monospaced IPs that are hard to read.
6. **Glass appears only on the tab bar and the back button.** These come
   from the system. Nothing else uses the iOS 26/27 material language.

---

## 1. Design principles for this app

1. **Status first, then the network, then controls.** Within a second the
   user should know: am I connected, how is my traffic routed (direct, relay
   or exit node), and is anything wrong.
2. **One prominent action per screen.** Each screen has at most one
   `.glassProminent` (filled) button at a time. Everything else uses `.glass`
   or a plain row. On Home the prominent button is either the connect control
   or the attention card's button, never both (§4.1.4).
3. **Glass only on the navigation layer.** The top bar, tab bar, toolbar
   buttons, sheets and floating controls are glass. Content (tiles, cards,
   rows) is opaque, which keeps contrast measurable and readable over
   anything. The one exception is the power control inside the hero tile
   (§4.1.2). That is glass over an opaque gradient, which is the place Apple
   intends glass for.
4. **Honest numbers.** Every tile names its data source and shows "—" when
   there is no data. It never shows "0". WireGuard handshakes mean
   *Active/Idle*, not online/offline (`APP_PLAN.md` §4.2). That wording stays.
5. **Native components wherever possible.** Use `List(.insetGrouped)`,
   `TabView`, `NavigationStack`, `.searchable`, `ContentUnavailableView`,
   `.sheet` with detents, `Menu`, and the system glass button styles. Custom
   views are limited to the hero tile, the summary tiles, the attention card
   and the icon circle.
6. **Nothing is lost.** Every feature reachable today stays reachable
   (§13 is the checklist).

---

## 2. Platform and API baseline

### 2.1 Deployment target vs the glass APIs

`project.yml` sets `deploymentTarget iOS: "17.0"` for the app, the extension
and the packages. Every glass API is `@available(iOS 26.0, *)` or later in the
iOS 27.2 SDK. The design therefore has two tiers, behind one set of
wrappers (§2.3):

| Tier | iOS | Look |
|---|---|---|
| Glass | 26.0+ | Liquid Glass (`glassEffect`, `.glass`/`.glassProminent`, system glass bars) |
| Fallback | 17.0–25.x | The same layout. Materials (`.regularMaterial`) where glass would be, and `.bordered`/`.borderedProminent` capsule buttons |

The app is built with the iOS 27.2 SDK and `Info.plist` has no
`UIDesignRequiresCompatibility`, so system bars, the tab bar, sheets, menus
and alerts already render as Liquid Glass on 26+. **Owner decision O1** (§15):
keep 17.0 with the fallback tier (recommended), or raise the iOS target to 26.0
and delete the fallback branches.

### 2.2 APIs checked against the SDK (Xcode 27.2, iPhoneOS27.2.sdk swiftinterface)

Seen with these signatures. Safe to design on:

| API | Module | Availability |
|---|---|---|
| `View.glassEffect(_ glass: Glass = .regular, in shape: some Shape = DefaultGlassEffectShape())` | SwiftUICore | iOS 26.0 |
| `Glass.regular`, `.clear`, `.identity`, `.tint(_ color: Color?)`, `.interactive(_ isEnabled: Bool = true)` | SwiftUICore | iOS 26.0 |
| `GlassEffectContainer(spacing: CGFloat? = nil) { … }` | SwiftUICore | iOS 26.0 |
| `View.glassEffectID(_:in:)`, `View.glassEffectUnion(id:namespace:)` | SwiftUICore | iOS 26.0 |
| `View.glassEffectTransition(_:)`, `GlassEffectTransition.identity` | SwiftUICore | iOS 26.0 (other cases **[VERIFY]**, not seen) |
| `ButtonStyle .glass`, `.glassProminent` | SwiftUI | iOS 26.0 |
| `View.buttonSizing(_:)` with `.automatic`, `.flexible` | SwiftUICore | iOS 26.0 |
| `ConcentricRectangle`, `.rect(corners:isUniform:)`, `Edge.Corner.Style.concentric` | SwiftUICore | iOS 26.0 |
| `View.tabBarMinimizeBehavior(_:)` with `.automatic`, `.onScrollDown` | SwiftUI | iOS 26.0 |
| `View.tabViewBottomAccessory { }` | SwiftUI | iOS 26.0 |
| `View.tabViewBottomAccessory(isEnabled:) { }` | SwiftUI | **iOS 26.1** |
| `ToolbarSpacer` | SwiftUI | iOS 26.0 (sizing cases **[VERIFY]**) |
| `ToolbarContent.sharedBackgroundVisibility(_:)` | SwiftUI | iOS 26.0 |
| `View.scrollEdgeEffectStyle(_:for:)` with `.automatic`, `.hard`, `.soft` | SwiftUI | iOS 26.0 |
| `View.safeAreaBar(edge:alignment:spacing:content:)` | SwiftUI | iOS 26.0 |
| `View.backgroundExtensionEffect()` | SwiftUI | iOS 26.0 |
| `View.searchToolbarBehavior(_:)` with `.automatic`, `.minimize` | SwiftUI | iOS 26.0 |
| `TabRole.search` | SwiftUI | iOS 18.0 |
| `View.matchedTransitionSource(id:in:)`, `NavigationTransition.zoom(sourceID:in:)` | SwiftUI | iOS 18.0 (zoom into a *detented* sheet **[VERIFY]**; fall back to the default sheet transition) |
| `View.searchScopes(_:scopes:)` | SwiftUI | iOS 16.4 |
| `View.symbolColorRenderingMode(_:)` | SwiftUICore | iOS 26.0 |
| `\.accessibilityReduceTransparency`, `\.accessibilityDifferentiateWithoutColor`, `\.colorSchemeContrast`, `\.accessibilityShowButtonShapes` | SwiftUICore | long-standing |

Present in the iOS 27 SDK (`anyAppleOS 27.0`), but semantics not checked.
**The design does not depend on these:** `TabRole.prominent`,
`View.toolbarMinimizationBehavior(_:for:)`,
`View.presentationPlacement(_:)` (`.automatic`, `.leading`, `.center`),
`NavigationTransition.crossFade`, `ToolbarContent.visibilityPriority(_:)`,
`reorderable`/`reorderContainer`. All are **[VERIFY]** before use. The one
place they might help is in §15 (O3).

### 2.3 One wrapper layer (new file `Sources/WantasticConsole/DesignTokens.swift`)

Put it next to `DesignScale.swift`, in the module both the app and the Console
screens already import. All glass and token use goes through it, so tier
decisions and the Reduce Transparency fallback live in one place:

```swift
// Sketch only: names are proposals.
public enum WTColor { … }            // §3 tokens, resolved through UIColor { traits in … }
public enum WTSpace { … }            // §10.2
public enum WTRadius { … }           // §10.3
extension View {
    func wtGlass(_ shape: some Shape, tint: Color? = nil, interactive: Bool = false) -> some View
    //  iOS 26+ && !reduceTransparency → glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
    //  iOS 26+ &&  reduceTransparency → background(WTColor.surfaceRaised, in: shape) + hairline stroke
    //  iOS 17–25                       → background(.regularMaterial, in: shape) + hairline stroke
    func wtProminentButton() -> some View   // .glassProminent | .borderedProminent + .buttonBorderShape(.capsule)
    func wtSecondaryButton() -> some View   // .glass          | .bordered          + .buttonBorderShape(.capsule)
    func wtTileBackground(_ tile: WTTile) -> some View  // §3.2 gradient + Increase Contrast stroke
}
```

Colours are defined in code with `UIColor { traitCollection in … }`, so the
Console module (a Swift package with no asset catalog) gets the light, dark and
increased-contrast variants without asset files.

---

## 3. Colour tokens

All contrast ratios are WCAG 2.x, computed for this document. "White" means
solid `#FFFFFF`. Text on tiles is never translucent, so the ratios hold.

### 3.1 Surfaces and text (system colours where they pass)

| Token | Light | Dark | Use |
|---|---|---|---|
| `bg` | `systemGroupedBackground` (#F2F2F7) | `systemGroupedBackground` (#000000) | Screen background |
| `surface` | `secondarySystemGroupedBackground` (#FFFFFF) | (#1C1C1E) | Cards, list sections |
| `surfaceRaised` | #FFFFFF + hairline | #2C2C2E + hairline | Reduce Transparency stand-in for glass |
| `hairline` | black 8% | white 10% | Card/tile stroke under Increase Contrast and Reduce Transparency, dark-mode tile edge |
| `textPrimary` | `label` | `label` | Titles, values |
| `textSecondary` | #6C6C70 (5.23:1 on #FFF, 4.69:1 on #F2F2F7) | #AEAEB2 (7.69:1 on #1C1C1E, 9.5:1 on #000) | **Essential** secondary text: IPs, path words, handshake times, footers |
| `textTertiary` | `secondaryLabel` | `secondaryLabel` | Non-essential metadata only, ≥15 pt (it composites to about 3.3:1) |
| `accent` | #0A6FE8 (4.72:1 on #FFF) | #409CFF (6.01:1 on #1C1C1E) | Tint, links, selected tab |
| `danger` | #C4271C (5.75:1) | #FF6961 (6.03:1 on #1C1C1E) | Destructive rows and buttons |

Do not use: #8E8E93 for text (3.26:1). #248A3D for text (4.40:1). Both are
fine as glyph colours (3:1 is enough for graphics).

### 3.2 Status tints (tiles, hero, icon circles)

Each tint is a top-leading → bottom-trailing linear gradient. Both stops
carry white text at ≥4.5:1, so the label, count and caption pass AA wherever
they sit. The same **top** colour is the solid fill for that status's 30 pt
icon circle in lists, and its text variant is used for words like "Direct".

| Token | Light top → bottom | White on top / bottom | Dark top → bottom | White on top / bottom | Text variant (light / dark) |
|---|---|---|---|---|---|
| `direct` (green) | #16884A → #0E6B37 | 4.51 / 6.61 | #1B7F45 → #0E5530 | 5.04 / 8.90 | #16884A (4.51) / #30D158 (8.42 on #1C1C1E) |
| `relay` (indigo) | #5856D6 → #3634A3 | 5.65 / 9.65 | #4A48C0 → #2B2990 | 7.05 / 11.52 | #5856D6 (5.65) / #7D7AFF (4.94) |
| `exit` (blue) | #0A6FE8 → #0050C0 | 4.72 / 7.22 | #0A63CF → #063F94 | 5.68 / 9.78 | = `accent` |
| `exitOff` (grey) | #6E6E73 → #48484A | 5.07 / 9.12 | #4A4A4F → #2C2C2E | 8.81 / 13.94 | `textSecondary` |
| `devices` (graphite) | #48484A → #1C1C1E | 9.12 / 17.01 | #48484A → #2C2C2E | 9.12 / 13.94 | `textPrimary` |
| `heroOn` (green) | #16884A → #0B5F30 | 4.51 / 7.80 | #167A41 → #0A4A26 | 5.39 / 10.39 | |
| `heroBusy` (blue) | #1F6FE0 → #1650B8 | 4.76 / 7.31 | #1E5BC2 → #123A85 | 6.31 / 10.66 | |
| `heroWarn` (orange) | #B85C00 → #8F4500 | 4.60 / 6.96 | #A65300 → #6E3500 | 5.44 / 9.67 | #B85C00 (4.60) / #FF9F0A (8.28) |

Dark mode: tiles sit on `#000`. The graphite and grey tiles would melt into
the background (#1C1C1E on #000 is 1.23:1), so **every tile and hero gets a
1 pt `hairline` stroke in dark mode**. Coloured tiles get it too, for a
consistent edge.

Increase Contrast (`colorSchemeContrast == .increased`): use the
**bottom** colour as a flat fill (no gradient), add the hairline stroke in
both modes, and make tile labels `.bold`.

Disconnected hero: the `surface` colour (not a gradient), so the only colour
on the screen is the `accent` connect button (§4.1.2).

---

## 4. Home

### 4.1 Layout

Implementation shape: `List(.insetGrouped)`, so section rows, swipe actions,
`.refreshable` and the system section radius stay native. The hero, tile grid
and attention card are list rows with `.listRowBackground(Color.clear)` and
`.listRowInsets(EdgeInsets())`, drawn edge to edge within the 16 pt section
margin. No navigation title is shown (Reminders style); the top bar carries
glass controls only.

#### 4.1.1 Top bar (system toolbar, glass on 26+)

| Placement | Control | Behaviour |
|---|---|---|
| `.topBarLeading` | **Account switcher**: a glass capsule `[● Personal ⌄]`. The dot is the state colour and has a shape too (filled = connected, ring = disconnected, half = busy), so it does not rely on colour alone | `Menu`. Connected: the accounts (core `accounts`) with the active one checked, then **Add account**, then **Manage accounts…** (→ Settings › Accounts). Disconnected or extension not running: the saved account name only (checked, disabled), the caption "Connect to switch accounts", and **Manage accounts…**. Haptic `.selection` on switch. |
| `.principal` | **Status capsule** `● Connected` (glass, `glassEffectID` so it morphs in) | Appears only once the hero has scrolled under the bar (`onScrollGeometryChange`, iOS 18+; hidden on 17). Tapping it scrolls back to the hero. It never toggles the VPN, so a mis-tap cannot disconnect. |
| `.topBarTrailing` | **Search** (glass circle, `magnifyingglass`) | Opens the search sheet (§4.4). |
| `.topBarTrailing` | **More** (glass circle, `ellipsis`) | `Menu`: Copy VPN address, Ping all peers (same op as the Peers toolbar), Share diagnostics (same `ShareLink` as Settings). |

The two trailing buttons share one glass background (a toolbar group, which
the system merges on 26+). A `ToolbarSpacer` separates them from the principal
item **[VERIFY spacer sizing]**.

#### 4.1.2 Hero connection tile

A full-width opaque tile, radius `r.hero` (26), height 128 pt (compact) or
144 pt. It uses the same anatomy as the grid tiles, so Home reads as one
family:

```
╭────────────────────────────────────────────╮
│ (✓)                                  ╭───╮ │   (✓) = state symbol, 30 pt white circle glyph
│                                      │ ⏻ │ │   ⏻   = power control, 64 pt circle, glass
│ Connected                            ╰───╯ │   title: status line (trayHeroStatus)
│ Personal · 10.255.0.12 · 18 ms             │   caption: account · VPN IP · gateway latency
╰────────────────────────────────────────────╯
```

| `HomeHero.tone` / `TrayState` | Background | Symbol | Title | Caption | Power control |
|---|---|---|---|---|---|
| `on` / `connected` | `heroOn` gradient | `checkmark.circle.fill` | "Connected" | account · IP · latency | `.glass` (white glass on green), `power` glyph white |
| `on` / `exitActive` | `heroOn` gradient | `arrow.up.right.circle.fill` | "Connected" | "via nyc-exit · 16 ms" | `.glass` |
| `warning` / `noInternet` | `heroWarn` gradient | `exclamationmark.triangle.fill` | "No internet" | "Reconnecting…" | `.glass` |
| `progress` (connecting/disconnecting) | `heroBusy` gradient | `arrow.triangle.2.circlepath` (rotating symbol effect; static with Reduce Motion) | "Connecting…" | account | `.glass`, existing `ProgressRing` around it, disabled |
| `off` / `disconnected`, `daemonDown` | `surface` (no gradient) | `power` in `textSecondary` | "Not connected" | account | **A `.glassProminent` capsule tinted `accent`: `[⏻ Connect]`**, trailing, height 44, width fits the localized label (`home.connect`: "Se connecter", "Verbinden", "Conectar", "اتصال"). It is never a text label squeezed into the circle. This is the clear primary on the screen |
| `notSignedIn` | (Home is replaced by onboarding sign-in, unchanged) | | | | |

- Accessibility: the **power control** (circle or capsule) is the toggle
  element, named "VPN", value = the status line, hint "Double-tap to
  connect/disconnect", identifier `connectControl`. The rest of the tile
  (symbol, title, caption) is one combined static text element that VoiceOver
  reads first ("Connected, Personal, 10.255.0.12, 18 milliseconds").
- The control morphs between the 64 pt circle (connected, busy, warning) and
  the capsule (disconnected) with `glassEffectID` on 26+ (a crossfade on 17–25
  and with Reduce Motion).
- The power control is the only tap target that changes the VPN. Tapping the
  rest of the tile does nothing (it is not a button), so a scroll tap cannot
  disconnect.
- Traffic (↓/↑) moves out of the hero into the "This iPhone" section (§4.1.5).
  The hero carries only what changes the user's next decision.
- **Owner decision O5:** this shrinks the 120–168 pt circle to a 64 pt
  control (a capsule when disconnected) in a tile. An alternative keeps a larger 96 pt circle centred in a
  taller tile (176 pt), which pushes the grid partly below the fold on SE.

#### 4.1.3 Network at a glance: 2×2 tiles

A `Grid` (equal row heights), gap `s.m` (12). Tile: radius `r.tile` (20),
minimum height 88 pt (compact) or 96 pt, 100/108 when the row has a caption,
padding 12. Anatomy as in Reminders: symbol
top-leading (white glyph in a 30 pt white-15% circle; the glyph alone passes),
value top-trailing (`type.tileValue`), label bottom-leading
(`type.tileLabel`), optional one-line caption under the label
(`type.tileCaption`, solid white).

| Tile | Tint | Symbol | Value | Label / caption | Source | No data | Tap |
|---|---|---|---|---|---|---|---|
| **Direct** | `direct` | `arrow.left.arrow.right` | count | "Direct" | `PeerBadge.of(peer) == .direct` over `status.peers` (same function as the Peers list) | "—" while disconnected or before the first status | Peers tab, filter **Direct** |
| **Relayed** | `relay` | `server.rack` | count | "Relayed" / caption "2 trying direct" when any are `.connecting` | badge ∈ {`.relay`, `.relayTCP`, `.connecting`}. `.connecting` counts here because its traffic still goes through the relay until direct is established | "—" | Peers tab, filter **Relayed** |
| **Exit node** | `exit` when active, `exitOff` when none | `arrow.up.right.circle` | "On" / "Off" (short words, not a name, so the top-trailing slot never truncates a host name) | "Exit node" / caption = exit name, or "Not in use" | `HomeViewState.exitValue` + `ExitPickerState` | caption "Connect to choose" when disconnected | Exit node **sheet** (§4.3). Identifier `exitNodeRow` moves here |
| **Devices online** | `devices` | `laptopcomputer.and.iphone` | online count | "Devices online" / caption "of 8" | `OverviewStore` (console session: `GetTenantDashboardSummary` devices online/total) | Console signed out: value "—", caption "Sign in to see". Load failed: last known value, or "—" if there is none | Console › Devices, or Console sign-in when signed out |

**Freshness of the Devices tile:** Home asks `OverviewStore` to load when Home
appears, on pull to refresh, and when the app returns to the foreground, at
most once every 60 s (no timer while Home is idle). While the Console session's
live `peer_event` stream is open (Console tab visited this session), online
counts follow it. Otherwise the tile shows the last loaded value. Peer tiles
(Direct, Relayed) follow the existing 2 s status poll, which runs only while
the app is active.

Notes:
- Local access is an on/off setting, not a count, so it is a row in
  "Sharing" (§4.1.5), not a tile.
- No tile counts "Active"/"Idle". Those stay a Peers sections concept.
- Disconnected: tiles keep their tint and show "—". They are not greyed out.
  The hero and attention card explain why.
- **Owner decision O2:** tile 4 could instead show tunnel **Active peers**
  (handshake < 3 min), which needs no console sign-in. Recommended: Devices
  online, because it gives the Console tab a reason to sign in and mirrors the
  web dashboard.
- iPad regular width and iPhone landscape: one row of four tiles.

**Label overflow rule (de/fr/es/ar at the capped size):** labels may wrap to
two lines. The grid row grows to fit the tallest tile, so all four tiles stay
equal height. The value uses `.minimumScaleFactor(0.8)` and
`.lineLimit(1)`. Captions use `.lineLimit(1)` with tail truncation. Proposed
labels: de "Direkt", "Über Relay", "Exit-Node", "Geräte online"; fr "Direct",
"Via relais", "Nœud de sortie", "Appareils en ligne"; es "Directos", "Por
relé", "Nodo de salida", "Dispositivos en línea"; ar "مباشر", "عبر المرحّل",
"عقدة الخروج", "الأجهزة المتصلة". The translators own the final wording.

#### 4.1.4 Attention card (one slot)

An opaque `surface` card, radius `r.card` (26), padding 16. Leading: a 36 pt
icon circle in the relevant tint. Then title (`type.cardTitle`), explanatory
text (`type.body`, `textSecondary`), and at most **one** full-width capsule
button. A trailing close button (`xmark`, glass circle 28 pt) appears only on
dismissible items.

Only the highest-priority true item is shown. When nothing applies, the card
is absent. There is no "All good" card.

| # | Trigger | Exists today? | Title / text | Button | Prominence | Dismissible |
|---|---|---|---|---|---|---|
| 1 | `home.showsAllowBanner && tunnelStatus == .invalid` | **Yes** (`HomeViewState.showsAllowBanner`) | "Allow the VPN configuration" / "iOS needs your permission once before Wantastic can connect." | **Allow** (`model.connect()`) | **Prominent**. The hero power control drops to `.glass` while this card shows | No (fixed by allowing) |
| 2 | `model.errorMessage != nil` | **Yes** for the message (`AppModel.errorMessage`). **New** for the retry: `AppModel` must remember the last failed op (connect, exit choice, toggle, account op) as a small enum | "Something went wrong" / the message | **Try again** (re-runs that op). Until the retry state exists, the card has no button and is dismiss-only | `.glass` | Yes (clears `errorMessage`) |
| 3 | `TrayState.noInternet` | **Yes** (tone `.warning`) | "No internet" / "Wantastic reconnects by itself when the network is back." | none | | No |
| 4 | Exit node active and the chosen exit is offline or not replying | **New pure logic** in `WantasticAppModel`: `ExitPickerState` checked row with `enabled == false`, or the last `PingResult` to the exit IP has no reply | "Exit node not responding" / "{name} isn't replying. Internet traffic stops until you choose another exit node or turn it off." | **Choose another** (opens the exit sheet) | `.glass` | No |
| 5 | Console signed out, VPN signed in | **New, trivial** (`ConsoleSession.phase == .signedOut`); dismissal kept in `@AppStorage("home.consoleCardDismissed")` | "See all your devices" / "Sign in to the console to see every device in your account, including offline ones." | **Sign in** (Console tab sign-in) | `.glass` | Yes |

Rule: never a plan, billing, trial or upgrade item (App Review 3.1.1; Billing
stays status-only).

When a card appears or leaves, the change animates (§11). VoiceOver announces
card 1, 2 and 4 when they appear (`AccessibilityNotification.Announcement`).

#### 4.1.5 Sections (inset rows with icon circles)

**This iPhone** (header uses the existing `home.thisDevice` key with the
`{device}` placeholder):

| Row | Leading circle | Trailing | Notes |
|---|---|---|---|
| VPN address | `accent`, `number` | `10.255.0.12` monospaced, LTR isolate | tap / context menu → Copy (existing `CopyableRow`, no bidi marks in the copy) |
| Latency | `accent`, `stopwatch` | "18 ms" (`CounterRow`, numeric roll) | gateway ping every 5 s while visible |
| Traffic | `accent`, `arrow.up.arrow.down` | "↓ 174.2 MB ↑ 23.2 MB" (`CounterRow`) | |

**Sharing:**

| Row | Leading circle | Control | Footer |
|---|---|---|---|
| Share this iPhone's local network | `direct`, `house.fill` | `PendingToggle` (`localToggle`) | existing `home.localFooter` |
| Allow this iPhone as exit node | `exit`, `arrow.up.forward.circle.fill` | `PendingToggle` (`offerToggle`) | existing `home.offerFooter` (battery, mobile data, extension memory). "Not available on this iPhone right now" when the core says unsupported |

**Peers** (shown only when connected and the list is non-empty): up to three
peers, most recent handshake first, using the Peers row (§5.2). Then a
**Show all peers** row → Peers tab. This gives Home the "My Lists" rhythm
without duplicating the Peers screen.

### 4.2 Wireframes

#### iPhone SE (375×667), connected, one attention item

```
 9:41                                    ▂▄▆ ▮
╭──────────────╮                    ╭─────────╮
│ ● Personal ⌄ │                    │ ⌕   ⋯  │      glass top bar (no title)
╰──────────────╯                    ╰─────────╯
╭───────────────────────────────────────────╮
│ (✓)                                  ╭──╮ │
│                                      │⏻ │ │      hero, heroOn gradient, 128 pt
│ Connected                            ╰──╯ │
│ Personal · 10.255.0.12 · 18 ms            │
╰───────────────────────────────────────────╯
╭────────────────────╮ ╭────────────────────╮
│ (⇄)              4 │ │ (▤)              2 │      tiles 165.5 wide, ≥88 tall
│                    │ │                    │
│ Direct             │ │ Relayed            │
╰────────────────────╯ ╰────────────────────╯
╭────────────────────╮ ╭────────────────────╮
│ (↗)            Off │ │ (▭)              6 │
│ Exit node          │ │ Devices online     │
│ Not in use         │ │ of 8               │
╰────────────────────╯ ╰────────────────────╯
╭───────────────────────────────────────────╮
│ (▲) Exit node not responding              │
│     nyc-exit isn't replying. Internet     │      attention card
│     traffic stops until you choose …      │
│ ╭───────────────────────────────────────╮ │
│ │            Choose another             │ │
│ ╰───────────────────────────────────────╯ │
╰───────────────────────────────────────────╯
 THIS IPHONE
╭───────────────────────────────────────────╮
│ (#) VPN address            10.255.0.12    │
 ╭─────────────────────────────────────────╮
 │  ⌂ Home   ⋮ Peers   ▦ Console   ⚙ Set.  │      floating glass tab bar
 ╰─────────────────────────────────────────╯
```

**Vertical budget on SE (points):** status bar 20 + top bar 44 = 64. Visible
content down to the tab bar ≈ 667 − 64 − 70 (floating tab bar + gap) = 533.

- Hero: 8 + 128 = 136. Gap 12.
- Grid: tiles are at least 88 tall. A tile with a caption needs 100 (padding
  12 + symbol 30 + gap 8 + label 20 + caption 16 + padding 12, rounded). A grid
  row takes the height of its tallest tile, so with captions the grid is
  100 + 12 + 100 = 212. Gap 16.
- Attention card: padding 16 + title 22 + text + gap 12 + button 44 + padding
  16. With 2 lines of text (40) that is 150; with 3 lines (60) it is 170.

Total with a 2-line card (Allow VPN, No internet, Sign in): 136 + 12 + 212 +
16 + 150 = 526 ≤ 533. The hero, all four tiles and the whole card, including
**Allow**, are above the fold. With a 3-line card (exit down, most error
messages) the total is 546. The title and text are visible, and the button sits
about 13 pt under the floating tab bar until the user scrolls. That is
acceptable for a `.glass` secondary action, and the card is announced to
VoiceOver when it appears. With no attention card, the "This iPhone" header
and its first rows show instead. The last rows (Sharing, Peers) are below the
fold on SE, as today. The list keeps the system bottom safe-area inset for the
floating tab bar, so every row can scroll fully clear of it.

#### iPhone SE, disconnected (no attention item)

```
╭──────────────╮                    ╭─────────╮
│ ○ Personal ⌄ │                    │ ⌕   ⋯  │
╰──────────────╯                    ╰─────────╯
╭───────────────────────────────────────────╮
│ (⏻)                                       │      surface card, no gradient
│                         ╭───────────────╮ │      glassProminent accent capsule
│ Not connected           │  ⏻  Connect   │ │      (width follows the language)
│ Personal                ╰───────────────╯ │
╰───────────────────────────────────────────╯
╭────────────────────╮ ╭────────────────────╮
│ (⇄)              — │ │ (▤)              — │
│ Direct             │ │ Relayed            │
╰────────────────────╯ ╰────────────────────╯
╭────────────────────╮ ╭────────────────────╮
│ (↗)            Off │ │ (▭)              6 │      devices still known (console)
│ Exit node          │ │ Devices online     │
│ Connect to choose  │ │ of 8               │
╰────────────────────╯ ╰────────────────────╯
 THIS IPHONE …   SHARING … (toggles disabled, "Connect to change this.")
```

#### Larger iPhone (≥ 760 pt tall)

The same structure with non-compact metrics: hero 144, tiles 96, `s.l`
section gaps. The Peers section is usually above the fold.

#### iPad regular width

Single column, readable width about 680 pt (up from 600 so four tiles fit),
centred. The tiles are one row of four. The hero spans the column. The tab
view uses `.sidebarAdaptable` (existing).

### 4.3 Exit node sheet (replaces the pushed picker)

A sheet with `.presentationDetents([.medium, .large])` and a drag indicator.
On 26+ the sheet background is glass by default. With `.matchedTransitionSource`
on the Exit tile and `.navigationTransition(.zoom(sourceID:in:))`, it zooms
out of the tile (crossfade with Reduce Motion).

```
            ───
 Exit node                               ✕
╭───────────────────────────────────────────╮
│ (⊘) Don't use an exit node             ✓  │   exit-none
╰───────────────────────────────────────────╯
╭───────────────────────────────────────────╮
│ (⇄) nyc-exit          Direct · 16 ms   ◌  │   exit-<ip>, spinner while pending
│ (▤) paris-vps         Relay · 42 ms       │
│ (·) old-laptop        Offline · No reply  │   disabled, textTertiary
╰───────────────────────────────────────────╯
 With an exit node, all your internet traffic
 and DNS lookups go through that device.
 [inline error from the reply, danger colour]
```

Row icons are the peer's path circle (§5.2). `ExitPickerState.message`
("Connect to change this.", unsupported, empty) appears as a
`ContentUnavailableView` in the sheet body when there are no rows. Pull to
refresh pings the candidates (existing). The selection haptic is `.selection`,
and the result is `.success`/`.error` from the reply.

### 4.4 Search sheet (Home top bar)

`.sheet` at `.large`, with `NavigationStack` and `.searchable(isPresented:)`
focused on open. Prompt: "Peers and devices".

- Section **Peers** (this tunnel): `PeerList.sections(_, query:)` results,
  Peers rows. Tap → dismiss, Peers tab, push `PeerDetailView` (the planned
  `wantastic://peers/<public-key>` route).
- Section **Devices in your account** (only when the console is signed in):
  `DevicesStore` search results, Console rows. Tap → Console tab, push
  Device detail.
- Empty query: recent searches are not stored (privacy). It shows the two
  section headers with "Type a name or IP address."
- No results: `ContentUnavailableView.search(text:)`.

**Owner decision O4:** this sheet, or a lighter version where the search
button simply switches to Peers with its search field focused.

---

## 5. Peers

### 5.1 Layout

```
 9:41
                 Peers                ╭────╮
                                      │ ))) │      glass toolbar button: Ping all (⌘R)
                                      ╰────╯
╭───────────────────────────────────────────╮
│ ⌕ Name or IP                              │      .searchable (⌘F)
╰───────────────────────────────────────────╯
 ╭──────────┬──────────┬──────────╮
 │   All 9  │ Direct 4 │ Relay 2  │                segmented Picker (filter)
 ╰──────────┴──────────┴──────────╯
 ACTIVE
╭───────────────────────────────────────────╮
│ (⇄) alex-macbook                  14 ms  › │
│     10.255.0.6 · Direct · 26 s ago         │
│ ────────────────────────────────────────── │
│ (⇄) build-server                  15 ms  › │
│     10.255.0.5 · Direct · 48 s ago         │
│ ────────────────────────────────────────── │
│ (▤) nas                           39 ms  › │
│     10.255.0.7 · Relay · 1 min ago         │
╰───────────────────────────────────────────╯
 IDLE
╭───────────────────────────────────────────╮
│ (☾) old-laptop                           › │
│     10.255.0.9 · Relay · 2 h ago           │
╰───────────────────────────────────────────╯
 Idle peers have not exchanged traffic for a
 few minutes. They are not necessarily offline.
```

- `List(.insetGrouped)`, sections **Active** and **Idle** (unchanged logic and
  footer `peers.idleFooter`). Rows are keyed by `publicKey`.
- **Filter:** a segmented `Picker` in the first list row, or in a
  `safeAreaBar(edge: .top)` on 26+ so it rides under the glass bar. Options:
  All / Direct / Relayed, each with a count. The Home tiles deep-link here
  with the filter preset. Idle is a section, not a filter.
- **Toolbar:** Ping all (`pingAll` identifier, ⌘R, spinner while running,
  existing haptic `Haptics.pingAll`). On 26+, `.searchToolbarBehavior(.automatic)`.
- `.tabBarMinimizeBehavior(.onScrollDown)` on the `TabView` (26+), so long
  lists get more room on SE.

### 5.2 Peer row (two lines, down from three)

| Part | Spec |
|---|---|
| Leading icon circle (30 pt) | Fill by badge: `.direct` → `direct` + `arrow.left.arrow.right`; `.relay`/`.relayTCP` → `relay` + `server.rack`; `.connecting` → `heroWarn` top colour + `arrow.triangle.2.circlepath`. In the **Idle** section, the same glyph on `exitOff` grey. White glyph, ≥4.5:1 |
| Line 1 | Peer name, `type.rowTitle`, one line, middle truncation |
| Line 2 | `IP · Path word · handshake`, `type.rowDetail`, `textSecondary`. The IP is monospaced and LTR-isolated. The path word uses the status **text variant** (§3.2), so "Direct" is #16884A (4.51:1) and not #248A3D |
| Trailing | Last ping "14 ms" or "No reply" (`monospacedDigit`, numeric roll), then the chevron |
| Swipe (trailing) | Ping, Copy IP (unchanged) |
| Context menu | Ping, Copy IP, Copy public key, Open in Console (when the console is signed in and the peer is in that account) |
| VoiceOver | one element: "alex-macbook, Direct, 14 milliseconds, handshake 26 seconds ago". Actions: Ping, Copy IP, Copy public key |

### 5.3 Peer detail

```
╭───────────────────────────────────────────╮
│              ╭──────╮                     │
│              │  ⇄   │  56 pt direct circle│      header card (surface)
│              ╰──────╯                     │
│            alex-macbook                   │
│      ╭───────────────────────╮            │
│      │ Direct connection     │ capsule    │      textPrimary on a 12% status tint
│      ╰───────────────────────╯            │
╰───────────────────────────────────────────╯
╭───────────────────────────────────────────╮
│                 Ping                      │      glassProminent, full width
╰───────────────────────────────────────────╯
╭─────────╮ ╭─────────╮ ╭─────────╮
│ 12 ms   │ │ 14 ms   │ │ 19 ms   │                min / avg / max mini tiles (surface)
│ min     │ │ avg     │ │ max     │
╰─────────╯ ╰─────────╯ ╰─────────╯
 0% loss · 2 ms jitter · via direct path
 CONNECTION
│ VPN address   10.255.0.6 │ Endpoint  203.0.113.4:41641 │ P2P  Established │
│ Last handshake  26 s ago │ Traffic ↓ … ↑ …              │
 Path explanation text (badge.explanationKey)
 KEYS
│ Public key  AbC…xyz  [Copy] │
```

All existing rows and actions stay: copyable IP, endpoint, public key, P2P
state, handshake, traffic, the explanation, and Ping (`count: 4`,
`interval_ms: 200`, `timeout_ms: 1000`) with min/avg/max/loss/jitter and the
path.

### 5.4 States

| State | View |
|---|---|
| Disconnected | `ContentUnavailableView` "Connect to see your peers", button **Connect** (`.glassProminent`, the screen's only prominent) |
| First load | Existing `PeersSkeleton` (redacted rows with grey icon circles; static with Reduce Motion) |
| No peers | `ContentUnavailableView` `peers.empty` / `peers.emptyBody` |
| No search results | `ContentUnavailableView.search(text:)` |
| Filter empty | "No direct peers right now" / "No relayed peers right now" + **Show all** |

---

## 6. Console

### 6.1 Signed in: root

```
                 Console
╭───────────────────────────────────────────╮
│ ╭──╮ alex@example.com                     │      account card (surface)
│ │AE│ Standard · Active                    │      44 pt initials circle (accent gradient)
│ ╰──╯                                      │
╰───────────────────────────────────────────╯
╭────────────────────╮ ╭────────────────────╮
│ (▭)              6 │ │ (◷)          98.9% │      tiles from GetTenantDashboardSummary
│ Devices online     │ │ Fleet uptime       │
│ of 8               │ │ 30 days with data  │
╰────────────────────╯ ╰────────────────────╯
╭────────────────────╮ ╭────────────────────╮
│ (⇅)        3.17 GB │ │ (☰)              3 │
│ Traffic            │ │ Recent activity    │
│ ↑ 581.7 MB         │ │ last: 30 min ago   │
╰────────────────────╯ ╰────────────────────╯
 MANAGE
│ (◎) Overview               › │   accent circle
│ (▭) Devices                › │   devices circle
│ (●) Account                › │   relay circle
│ (▭) Billing   Standard · Active › │   exitOff circle, status only
 IN THE WEB CONSOLE
│ (⋮) Topology           ↗ │
│ (↗) Exit nodes         ↗ │
│ (⌂) Local access       ↗ │
│ (✓) Access control     ↗ │
 Opens in Safari, where your web console session lives.
```

- Tiles: Devices online → Devices. Fleet uptime → Overview (uptime is the
  average of bars with score ≠ −1, skipping no-data days, unchanged).
  Traffic → Overview. Recent activity → Overview, scrolled to activity.
  Tints: `devices`, `direct`, `exit`, `relay`. While loading, tiles show
  `.redacted(.placeholder)`. On a store error, values are "—" and an inline
  attention card says "Couldn't load your account" with **Try again**
  (`.glass`).
- The plan appears only as text ("Standard · Active"). No upgrade button or
  link anywhere (3.1.1/3.1.3).
- Browser rows keep `arrow.up.forward.app` and `client=app-ios` on every URL
  (`ConsoleLink`), and keep the identifiers `console-<section>`.
- Regular width: `NavigationSplitView`. The sidebar is the same sections with
  icon circles. The detail shows the root dashboard when nothing is selected.

### 6.2 Overview, Devices, Device detail, Account

- **Overview:** a "This iPhone" card (name, IP, online dot plus the word
  "Online", which is not colour-only), then the four tiles, then **Recent
  activity** as inset rows (leading icon by event type, trailing relative
  time). The "this device in another account" and "unknown" variants stay.
- **Devices:** inset list, `.searchable`, sort `Menu` in the toolbar (glass
  button, `arrow.up.arrow.down`), `.refreshable`. Row: an icon circle by
  status (online `direct`, offline `exitOff`, plus a text status word), name,
  line 2 "VPN IP · OS · last seen". Swipe Rename / Remove (destructive,
  confirmation, "this iPhone" wording when it is this device). Context menu
  Copy IP / Open in browser. Live `peer_event` updates animate as list
  changes (§11).
- **Device detail:** a header card like Peer detail (status circle, name,
  status capsule). Then sections unchanged: IPs, endpoint/country, client
  type, created/last seen, traffic, **Notes** (edit/save/cancel), **Offline
  alert** toggle, **Ping**, **Rename**, **Remove** (destructive, last). WUSP,
  Winbox, SSH, tools and backups stay "Open in browser" rows.
- **Account:** profile rows (read-only) + "Edit in browser", **Sign out**,
  then a separate last section with **Delete account…** (destructive,
  `openAccountDeletion`). The deletion sheet keeps its text and fields
  (`deletionEmail`, `deletionPassword`, `confirmDeletion`, `cancelDeletion`).
  It is presented at `.large`, non-dismissible by swipe while a request is in
  flight. "Delete account permanently" is the sheet's one prominent button,
  styled `danger` (`.glassProminent` tinted `danger` on 26+,
  `.borderedProminent` + `.tint(danger)` before). The web-page fallback stays.

### 6.3 Signed out: sign-in

The Reminders "explanatory card" pattern, then the form:

```
╭───────────────────────────────────────────╮
│                ╭──────╮                   │
│                │  ▦   │  accent circle    │
│                ╰──────╯                   │
│        Sign in to your console            │
│  Manage devices, see who's online and     │
│  delete your account. This doesn't change │
│  which account this iPhone's VPN uses.    │   signin.tunnelNote (iPhone variant)
╰───────────────────────────────────────────╯
 │ Email          alex@example.com │
 │ Password       ••••••••         │
 │ Keep me signed in          [on] │
╭───────────────────────────────────────────╮
│                 Sign in                   │   glassProminent (the one prominent)
╰───────────────────────────────────────────╯
        Forgot password?   ·   Use browser                 plain buttons
```

The sub-flows are unchanged in logic and restyled in the same card + form +
one prominent button pattern:

- **Code:** `.oneTimeCode` field; Verify (prominent); Send again; Back.
- **CAPTCHA:** the SVG in its web view inside a `surface` card; Submit; Back.
- **Passkey:** the card text plus **Finish in browser** (prominent); Back.
- **Reset:** email → code → new password → done.

The I-D2 hand-off, when it lands, adds a **Continue with this iPhone's
account** prominent button above the form, and the form becomes secondary.

**`.deleted` phase:** a full-screen `ContentUnavailableView`-style card:
"Your account was deleted" with the signed-out explanation, then the sign-in
card.

---

## 7. Settings

`List(.insetGrouped)`, `settingsList` identifier. Each row has a 30 pt icon
circle in iOS Settings style.

```
                 Settings
 ACCOUNTS
│ (PE) Personal      10.255.0.12   ✓ │    initials circle (accent), IP textSecondary mono
│ (WO) Work          10.80.0.4       │    swipe: Rename · Remove
│ (+)  Add account                   │
 Connect to manage accounts.                (footer when the extension is down)
 CONSOLE
│ (●) Signed in as alex@example.com  │
│ (🗑) Delete account…                │    danger text, settingsDeleteAccount
 Deletes your Wantastic account and everything in it.
 PRIVACY
│ (✋) Your data and Wantastic      › │    sheet: DeclarationView(.review)
│ (◐) Privacy Policy              ↗ │    SafariView sheet
│ (≡) Terms of Service            ↗ │
 DIAGNOSTICS
│ (⧉) Copy diagnostics               │
│ (⇪) Share diagnostics              │    ShareLink(.txt), notice line before sharing
│ (↺) Reset VPN configuration…       │    danger, confirmation dialog
 LANGUAGE
│ (文) Change in iOS Settings      ↗ │
 ABOUT
│ (i) Version              1.0 (42) │
│ (⚙) Core                 v1.0.1xx │
│ (§) Open-source licenses        › │
```

Icon circle tints: Accounts `accent`; Console `relay`; Delete `danger`;
Privacy `direct`; Diagnostics `devices`; Reset `danger`; Language `exit`;
About `exitOff`. **Delete account… stays a top-level row in Settings**, the
second section, never more than one tap away (App Review 5.1.1(v)). The
Console › Account entry stays as well.

---

## 8. Onboarding (data declaration → sign-in → VPN permission)

The order and text are unchanged (guideline 5.4, data declaration first).
Restyled in the same language:

- A 96 pt gradient icon circle (`accent` gradient) with the existing symbol,
  a large title (`type.screenTitle`), body text in `textSecondary`, then one
  full-width `.glassProminent` capsule pinned to the bottom with
  `safeAreaBar(edge: .bottom)` on 26+ (`safeAreaInset` before). Secondary
  links are plain buttons under it.
- Data declaration: the declaration text in a `surface` card, scrollable.
  **Continue** stays disabled until the user has scrolled to the end, if that
  is the current behaviour; otherwise unchanged.
- VPN permission: an explanatory card ("iOS will ask to add a VPN
  configuration…") and **Allow**.

---

## 9. Tab bar, toolbars and sheets

- **Tab bar:** four tabs, the same icons (`house.fill`,
  `point.3.connected.trianglepath.dotted`, `rectangle.3.group`, `gearshape`).
  On 26+ the system Liquid Glass bar is used, with
  `.tabBarMinimizeBehavior(.onScrollDown)` on iPhone. iPad keeps
  `.sidebarAdaptable`. A search tab (`TabRole.search`) is **not** added;
  search lives in the Home top bar and per list (O4).
- **Bottom accessory (owner decision O3):** on Peers, Console and Settings,
  `.tabViewBottomAccessory(isEnabled: selectedTab != .home)` (**26.1+**) shows
  a mini status bar `● Connected · Personal   [⏻]`, like Music's now-playing.
  You can see and change the VPN state from any tab, and it collapses inline
  when the tab bar minimizes. Cost: about 48 pt on SE. On 26.0 and earlier it
  is not shown. The power button there is `.glass` (never prominent) with the
  same toggle semantics and haptics as the hero.
- **Toolbars:** all toolbar buttons are icon-only glass circles with text
  labels for VoiceOver (`Label(_, systemImage:)` with `.labelStyle(.iconOnly)`).
  Groups of related buttons share one glass background. Back buttons are the
  system's.
- **Scroll edges:** `.scrollEdgeEffectStyle(.soft, for: .top)` on Home so
  tiles fade under the glass bar; system default elsewhere.
- **Sheets:** exit node and search are sheets (§4.3, §4.4). The data
  declaration, Safari and account deletion stay sheets. Detents are
  `[.medium, .large]` for pickers and `[.large]` for forms. On 26+ sheet
  backgrounds are glass (system). With Reduce Transparency the system makes
  them opaque. Alerts and confirmation dialogs stay system (rename, remove,
  reset VPN).

---

## 10. Typography, spacing, radii

### 10.1 Type scale (Dynamic Type, capped)

`DesignScale.maxTypeSize` stays `.large` (the system default). Every style
below is a **text style**, so it scales down for xSmall…Large settings and
stops growing at Large. Sizes are at Large.

| Token | Style | Size (pt) | Weight / design | Use |
|---|---|---|---|---|
| `type.screenTitle` | `.largeTitle` | 34 | bold | Onboarding titles, large nav titles (Peers, Console, Settings) |
| `type.tileValue` | `.title` | 28 | bold, `.rounded`, `monospacedDigit` | Tile counts, hero mini tiles |
| `type.heroTitle` | `.title2` | 22 | bold | Hero status ("Connected") |
| `type.cardTitle` | `.headline` | 17 | semibold | Attention card title, detail header name |
| `type.rowTitle` | `.body` | 17 | regular (semibold for account names) | List row titles |
| `type.body` | `.subheadline` | 15 | regular | Card explanation text |
| `type.tileLabel` | `.subheadline` | 15 | semibold | Tile labels |
| `type.rowDetail` | `.footnote` | 13 | regular; IPs `.monospaced()` | Row line 2 |
| `type.tileCaption` | `.footnote` | 13 | medium | Tile caption ("of 8") |
| `type.heroCaption` | `.footnote` | 13 | medium, `monospacedDigit` | Hero caption |
| `type.footer` | `.footnote` | 13 | regular | Section footers |

Compact height (`DesignScale.isCompactHeight`) does not change type sizes. It
changes only the spacing and tile/hero heights. Large navigation titles stay
inline in compact height (existing `adaptiveTitleDisplay`).

### 10.2 Spacing (4 pt grid)

| Token | Value | Use |
|---|---|---|
| `s.xs` | 4 | icon–text gaps inside tiles |
| `s.s` | 8 | line gaps in cards, top margin above the hero |
| `s.m` | 12 | tile grid gap, tile padding, hero → grid |
| `s.l` | 16 | screen side margin (matches the inset list section margin), card padding, grid → card |
| `s.xl` | 20 | list row horizontal inset on 26+ (`DesignScale.rowHorizontalInset`) |
| `s.xxl` | 24 | section gap (regular height) |
| `s.xxxl` | 32 | onboarding block gaps |

In compact height the section gap uses `.listSectionSpacing(.compact)`
(existing `denseList`), and the hero, tiles and rows use the compact values in
`DesignScale`. New `DesignScale` members: `heroTileHeight` 128/144,
`tileMinHeight` 88/96 (100/108 with a caption).

### 10.3 Corner radii

All radii use continuous corners (`RoundedRectangle(cornerRadius:style: .continuous)`).
Anything nested inside a tile or card uses `ConcentricRectangle`/`.concentric`
on 26+, so inner shapes follow the outer radius minus the padding.

| Token | Value | Use |
|---|---|---|
| `r.tile` | 20 | Summary tiles, Peer detail mini tiles (16) |
| `r.hero` | 26 | Hero tile |
| `r.card` | 26 | Attention card, header cards. Matches the iOS 26/27 inset section radius in the screenshots **[VERIFY against the system list section on device and use the same value]** |
| `r.capsule` | capsule | All buttons, status capsules, the account switcher |
| `r.circle` | circle | Icon circles (30 pt rows, 36 pt cards, 56 pt detail headers, 96 pt onboarding), power control |

---

## 11. Motion and haptics

Motion keeps `Motion.swift`: `spring` (0.42 s response, 0.78 damping),
`list` (snappy 0.32 s) and `counter` (smooth 0.35 s). With Reduce Motion each
becomes a 0.15–0.2 s ease-in-out crossfade (`\.reducedMotion`, including the
UI-test override).

| Moment | Animation | Reduce Motion | Haptic (existing `Haptic`) |
|---|---|---|---|
| Hero state change | Gradient crossfades between tones (`Motion.spring`); symbol `.contentTransition(.symbolEffect(.replace))`; caption numeric roll | crossfade, no symbol effect | `Haptics.hero(from:to:)` → `.success` connected, `.warning` no internet, etc. (unchanged) |
| Power press | `PressScale` 0.94 + `Glass.interactive()` response on 26+ | no scale | none on press, result haptic above |
| Connecting | `ProgressRing` rotation; hero symbol rotates | static ring at 30%, no rotation | none |
| Tile value change | `.contentTransition(.numericText())` | `.opacity` | none (no haptic for passive updates) |
| Tile press | system button highlight, slight scale 0.97 | highlight only | none |
| Attention card in/out | `.move(edge: .top).combined(with: .opacity)` with `Motion.spring` | opacity | `.warning` when items 1, 2 or 4 appear |
| Status capsule in top bar | `glassEffectID` morph from nothing (26+) | opacity | none |
| Exit sheet | zoom from the Exit tile (`matchedTransitionSource`) | system crossfade | `.selection` on choice; `.success`/`.error` on result |
| Account switch | menu dismiss, hero caption morph | crossfade | `.selection`; result `.success`/`.error` |
| Toggles (local access, exit offer) | system toggle + pending spinner | — | `Haptics.toggle(requested:now:failed:)` (unchanged) |
| Ping all | toolbar spinner; row latencies roll | crossfade | `Haptics.pingAll(reply)` (unchanged) |
| List changes (peers, devices) | `Motion.list` on the `signature` value (unchanged) | crossfade | none |
| Pull to refresh | system | system | system |

There are no decorative loops. Nothing animates while the screen is idle,
except the connecting ring, which runs only during an operation.

---

## 12. States, accessibility, RTL, localization

### 12.1 Empty, loading and error states (summary)

| Screen | Loading | Empty | Error |
|---|---|---|---|
| Home | Hero shows "Connecting…"/status from `TunnelStatus`; tiles "—" until the first status | n/a | Attention card #2; exit errors inline in the sheet |
| Peers | `PeersSkeleton` | `peers.empty`; filter-empty; search-empty | `errorMessage` shown in an alert-free inline row at the list top with Try again |
| Console | Tiles and rows `.redacted(.placeholder)` | Devices: "No devices yet" `ContentUnavailableView` | Inline card "Couldn't load…" + Try again; action errors stay alerts (existing `actionError`) |
| Settings | Accounts "Loading…" row | "Connect to manage accounts" footer | Account op errors inline under the section |
| Search | — | "Type a name or IP address." | `ContentUnavailableView.search` |

### 12.2 Accessibility

- **Contrast:** §3 lists every computed pair. Text on tiles and on the
  `surface` (white or #1C1C1E) cards and rows uses only those pairs, so it is
  ≥4.5:1 in light and dark. Text on any *tinted* background other than the
  §3.2 gradients (status capsules on a 12% tint, selected rows) uses
  `textPrimary`, never a status text colour, until that exact pair is
  computed. Glyph-only graphics are ≥3:1.
- **Reduce Transparency:** `wtGlass` swaps glass for `surfaceRaised` + hairline
  (§2.3). System bars, sheets and the tab bar follow the system setting. Tiles
  and cards are already opaque, so nothing else changes.
- **Increase Contrast:** flat bottom-stop fills, hairline strokes, bold tile
  labels (§3.2).
- **Differentiate Without Color:** every status has a distinct symbol *and* a
  word (Direct/Relay/Trying, Online/Offline, Connected/Not connected). The
  account-switcher dot has a different shape per state.
- **Button Shapes:** glass buttons already have shapes; plain-text buttons
  (Forgot password, Use browser) get `.buttonStyle(.bordered)` when
  `accessibilityShowButtonShapes` is on.
- **VoiceOver:**
  - Hero: one toggle "VPN", value = status line.
  - Tiles: one button each, "Direct peers, 4" / "Exit node, off, not in use" /
    "Devices online, 6 of 8", hint "Shows …".
  - Attention card: header trait on the title; button label = button text.
  - Rows: combined labels as in §5.2.
  - Top bar: "Account, Personal, connected", "Search", "More".
  - Rotor order: hero → tiles (left-to-right, top-to-bottom; mirrored in RTL)
    → card → sections.
- **Dynamic Type:** capped at Large (`DesignScale.maxTypeSize`). Layouts must
  also work at xSmall. The `ax-xxl` and `xxl` screenshot sets must look the
  same as Large.
- **Touch targets:** ≥44×44 pt (tiles, rows, toolbar circles, the 64 pt power
  control, the 28 pt close button with a 44 pt hit area).

### 12.3 RTL (Arabic)

- Use leading/trailing everywhere. The tile symbol is top-*leading*, value
  top-*trailing*, label bottom-*leading*, so the layout mirrors. The power
  control is trailing in the hero.
- Directional symbols: `arrow.left.arrow.right` is symmetric. The
  `arrow.up.right.*` and `arrow.up.forward.*` exit/browser glyphs use the
  `forward` variants where they exist, so they mirror. The chevron is system.
- IPs, endpoints, keys and byte counts stay LTR-isolated (the existing
  `s.ltr(...)` display, plain copy). Counts use Western digits as today; the
  catalogs decide.
- Gradients are not mirrored. The light source stays top-leading in both
  directions, which reads correctly.
- Re-shoot `arabic-*` screenshots.

### 12.4 New strings (English; add to all five languages in `IOSCatalog.swift` / `ConsoleCatalog.swift`)

Existing keys are reused wherever possible (`home.*`, `peers.*`, `exit.*`,
`settings.*`, `{device}` placeholder). New keys:

```
home.tile.direct            "Direct"
home.tile.relayed           "Relayed"
home.tile.relayedTrying     "{count} trying direct"
home.tile.exit              "Exit node"
home.tile.exitOn            "On"
home.tile.exitOff           "Off"
home.tile.exitNotInUse      "Not in use"
home.tile.connectToChoose   "Connect to choose"
home.tile.devices           "Devices online"
home.tile.devicesOf         "of {total}"
home.tile.signInToSee       "Sign in to see"
home.hero.notConnected      "Not connected"
home.hero.via               "via {name}"
home.account.label          "Account"
home.account.connectToSwitch "Connect to switch accounts"
home.account.manage         "Manage accounts…"
home.more                   "More"
home.copyVPNAddress         "Copy VPN address"
home.sharing                "Sharing"
home.peers                  "Peers"
home.showAllPeers           "Show all peers"
home.attention.allowTitle   "Allow the VPN configuration"
home.attention.allowBody    "iOS needs your permission once before Wantastic can connect."
home.attention.errorTitle   "Something went wrong"
home.attention.retry        "Try again"
home.attention.dismiss      "Dismiss"
home.attention.noInternetTitle "No internet"
home.attention.noInternetBody  "Wantastic reconnects by itself when the network is back."
home.attention.exitDownTitle   "Exit node not responding"
home.attention.exitDownBody    "{name} isn't replying. Internet traffic stops until you choose another exit node or turn it off."
home.attention.exitDownAction  "Choose another"
home.attention.consoleTitle    "See all your devices"
home.attention.consoleBody     "Sign in to the console to see every device in your account, including offline ones."
home.attention.consoleAction   "Sign in"
search.title                "Search"
search.prompt               "Peers and devices"
search.peers                "Peers"
search.devices              "Devices in your account"
search.hint                 "Type a name or IP address."
peers.filter.all            "All"
peers.filter.direct         "Direct"
peers.filter.relayed        "Relayed"
peers.filterEmptyDirect     "No direct peers right now"
peers.filterEmptyRelayed    "No relayed peers right now"
peers.showAll               "Show all"
console.tile.uptime         "Fleet uptime"
console.tile.uptimeCaption  "{days} days with data"
console.tile.traffic        "Traffic"
console.tile.activity       "Recent activity"
console.tile.activityLast   "last: {time}"
console.manage              "Manage"
console.loadFailed          "Couldn't load your account"
a11y.tile                   "{label}, {value}"
a11y.tileHint               "Shows {label}"
a11y.accountStatus          "Account, {name}, {status}"
```

The bottom accessory (O3) reuses `home.vpn`, `home.connect` and
`home.disconnect`.

---

## 13. Feature reachability checklist (nothing dropped)

| Feature today | Where it is after the redesign |
|---|---|
| Connect / disconnect | Home hero power control (`connectControl`); bottom accessory on other tabs (O3) |
| Status line (`trayHeroStatus`) incl. exit name, no internet | Hero title/caption; top-bar status capsule when scrolled |
| Allow VPN configuration banner | Attention card #1 |
| VPN address (copy), latency, traffic | Home › This iPhone |
| Exit node picker (none, candidates, latency, pending spinner, inline error, footer, message states) | Exit tile → exit sheet (`exitNodeRow`, `exit-none`, `exit-<ip>`) |
| Share local network toggle (pending, footer) | Home › Sharing (`localToggle`) |
| Allow this iPhone as exit node (pending, cost footer, unsupported text) | Home › Sharing (`offerToggle`) |
| Pull to refresh on Home | unchanged |
| Peers list, Active/Idle sections, idle footer, search (⌘F) | Peers (+ filter) |
| Ping all (⌘R) | Peers toolbar (`pingAll`); also Home › More |
| Swipe Ping / Copy IP; context Copy key, Open in Console | Peers rows (unchanged) |
| Peer detail (IPs, endpoint, P2P, handshake, traffic, path explanation, Ping stats, copy key) | Peer detail (restyled) |
| Disconnected / empty / search-empty Peers states | §5.4 |
| Console sign-in incl. code, CAPTCHA, passkey, reset, browser, keep signed in, tunnel note | Console signed-out (§6.3) |
| Console `.deleted` phase | §6.3 |
| Overview (this iPhone card variants, devices, traffic, uptime, plan, recent activity) | Console root tiles + Overview |
| Devices (search, sort, refresh, swipe rename/remove, context copy/open, live status) | Console › Devices |
| Device detail (all fields, notes, offline alert, ping, rename, remove, browser rows) | Console › Device detail |
| Account (profile, edit in browser, sign out, Delete account… + sheet) | Console › Account (`openAccountDeletion`, deletion identifiers) |
| Billing (status only) | Console › Manage › Billing row (no link) |
| Topology, Exit nodes, Local access, Access control in browser (`client=app-ios`) | Console › In the web console (`console-*`) |
| Accounts: switch, rename, remove, add, "connect to manage" | Settings › Accounts; switch also in the Home account menu |
| Console signed-in state + Delete account… | Settings › Console (`settingsDeleteAccount`) |
| Your data and Wantastic, Privacy Policy, Terms | Settings › Privacy |
| Copy / Share diagnostics, Reset VPN configuration | Settings › Diagnostics; Share also in Home › More |
| Language | Settings › Language |
| Version, core version, licenses | Settings › About |
| Onboarding: declaration → sign-in → VPN permission | §8 (order unchanged) |
| iPad sidebar, split views, keyboard shortcuts | unchanged |
| Deep links `wantastic://home|peers/<key>|console/account|settings/diagnostics` | unchanged; search uses the peers route |
| DEBUG UI-test fixtures (forced dark, reduce motion, fixture states) | unchanged; all redesign states must be reachable by fixtures (§14) |

UI-test identifiers to keep: `connectControl`, `exitNodeRow`, `exit-none`,
`exit-<ip>`, `localToggle`, `offerToggle`, `pingAll`, `settingsList`,
`settingsDeleteAccount`, `openAccountDeletion`, `deletionEmail`,
`deletionPassword`, `confirmDeletion`, `cancelDeletion`, `console-<section>`.
`WantasticiOSUITests` taps `exitNodeRow` and expects a pushed picker. With the
sheet, the test's wait condition changes from a navigation title to the sheet's
`exit-none` row. That test edit is part of the Home phase.

---

## 14. Implementation phases and gates

Each phase is one reviewable change. Phases run one build at a time on the
single **Wantastic SE** simulator.

| Phase | Scope | New pure logic (unit-tested in `WantasticAppModel`) |
|---|---|---|
| A | `DesignTokens.swift` (colours, spacing, radii, `wtGlass`, button wrappers, tile background), `DesignScale` additions | `HomeTiles.derive(status:, console:)` → four tile models with "—" rules |
| B | Home: top bar, hero tile, tiles, attention card, sections, exit sheet | `HomeAttention.pick(...)` priority function incl. exit-down detection |
| C | Peers: two-line rows, icon circles, filter, detail header and ping tiles | `PeerFilter` + counts |
| D | Console: root dashboard, restyled screens, sign-in card | — |
| E | Settings + onboarding restyle | — |
| F | Search sheet (O4), bottom accessory (O3) | `SearchResults.merge(peers:, devices:, query:)` |

UI-test fixtures (`UITestFixtures.swift`, DEBUG only): add fixtures for each
attention item, exit-down, console signed out, filter-empty and search. All
stay `#if DEBUG`, compiled out of Release.

Gates per phase: package tests on macOS, the iOS app build, UI tests, then
re-shoot the screenshot set with the same names (`light-*`, `dark-*`,
`arabic-*`, `xxl-*`, `ax-xxl-*`) and compare against §4.2, §5.1, §6.1 and §7.

---

## 15. Owner decisions

| # | Question | Options | Recommendation |
|---|---|---|---|
| O1 | iOS deployment target | (a) keep 17.0 with the fallback tier; (b) raise to 26.0 and drop fallbacks | (a) for 1.0; revisit after launch analytics |
| O2 | Home tile 4 | (a) Devices online (console); (b) Active peers (tunnel) | (a) |
| O3 | Connection bar above the tab bar on Peers/Console/Settings (26.1+) | (a) yes; (b) no | (a), but turn it off in compact height if SE testing shows it crowds lists |
| O4 | Home search | (a) sheet over peers + account devices; (b) jump to Peers search | (a) |
| O5 | Connect control size | (a) 64 pt control inside the hero tile; (b) 96 pt centred circle in a taller hero | (a) |

**Decided by the owner (2026-12-04):** the recommended option for each:
O1 (a) iOS 17 target with fallbacks, O2 (a) Devices online, O3 (a)
connection bar above the tab bar on 26.1+, O4 (a) search sheet, O5 (a)
64 pt control.

**Owner rule (2026-12-04): every error, blocked or attention state offers
"Get help"** (`help.get` in the app's catalog, `common.getHelp` in the
console's, all five languages). It opens `WTHelp.docsURL`
(https://wantastic.app/docs; use a more specific docs page once one
exists) through `WTGetHelpButton` in DesignTokens.swift: a glass capsule
beside an attention card's action (its icon alone when a long translation
would not fit), a link under inline and list errors, and a button in the
error alerts.
