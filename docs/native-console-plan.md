# Native Wantastic console for macOS: plan

Status: plan, 3 Dec 2026. Nothing in this document is built yet.

## 0. Where the native console is today

**It does not exist yet.** What the Mac app has:

- `apple/Sources/WantasticKit/ConsoleClient.swift`: an actor that speaks the
  console's encrypted RPC channel (`wss://console.wantastic.app/ws`): X25519
  key exchange, then each request and reply sealed with `SessionCipher`
  (HKDF-SHA256, salt `wantastic-ws-session-v1`, info `ws-session:<id>`,
  AES-256-GCM, counter nonces). It is tested only over an in-memory
  `PipeTransport` (`Tests/WantasticKitTests/ConsoleClientTests.swift`).
  There is **no real websocket transport** (`URLSessionWebSocketTask`), no
  session or cookie handling, no event stream and no UI.
- The tray's "Open console" (`TrayMenu.swift`, `openConsole`) opens
  `https://console.wantastic.app` in the default browser.
- Sign-in on the Mac is the **device claim** (`SignIn.swift`, `ClaimWaiter`:
  core ops `claim.wait` and `config.from_claim`). It gives the tunnel its
  WireGuard configuration. It does **not** give the app a console session.

So "running the native console" needs Phase 1 below. Until Phase 1 is done,
the console is only the web console.

## 1. Goals and non-goals

Goals:

- A native SwiftUI window, opened from the tray ("Open Wantastic…"), that
  covers day-to-day console use: fleet overview, devices, device detail
  (later with WUSP pages), topology, exit nodes, local access, access
  control, account (including in-app account deletion) and billing status.
- The web console stays the fallback. Every native screen has an "Open in
  browser" action that goes to the same page on the web console.
- Same wire protocol as the web console and the Android app. Native work
  needs no hub or portal change except where this plan names one.

Non-goals for the native app:

- Buying plans, Stripe checkout or the Stripe billing portal (guideline
  3.1.3, option (a) in `docs/app-store/checklist.md`).
- Account sign-up (stays on the web; the review notes already say so).
- Ask AI / Copilot, WISP manager, Winbox, web SSH, web proxy and port scans
  until the late phases (section 12), and only if the owner wants them.

## 2. What the server side offers (read from ISPApp-TunnelHub)

### 2.1 The channel

- `GET /ws` (`cmd/web/portal/pkg/wsgrpc/tenant_proxy.go`, `HandleWebSocket`).
  On upgrade the proxy reads the `tenant_session` cookie. A valid cookie
  makes the socket authenticated from the start (tenant ID and gRPC session
  token on the socket) **and** starts the Redis event subscription for that
  account (`subscribeToRedisEvents`).
- The proxy sends `{"type":"key_exchange","server_public_key","session_id",
  "tenant_id"?}`; the client answers `{"type":"key_exchange",
  "client_public_key"}`; the proxy answers `{"type":"key_exchange_complete"}`.
- Requests: `{"type":"encrypted","ciphertext"}` whose plaintext is
  `{"id","service","method","request"}`. Replies: plaintext
  `{"id","type":"response"|"error","response"|"error"}`.
- Unsolicited events arrive sealed too (`redis_handler.go`,
  `sendEventToSession`) and carry no `id`: `peer_event`, `peer_status`,
  `event` (for example `device_auth_popup`), `topology_event`,
  `links_event`, `wisp_event`. `ConsoleClient.handle` drops them today.
- Plain (unsealed) control frames the client sends:
  `subscribe_peer` / `unsubscribe_peer` / `subscribe_wusp` /
  `unsubscribe_wusp` with `{"peer_id"}`, and `ping` (answered with `pong`).
- `CheckOrigin` refuses an upgrade with no `Origin` header unless the host is
  localhost. **The native client must send
  `Origin: https://console.wantastic.app`.** (Its allowed list is built
  partly from the host parsed out of the `Origin` header itself, so in
  practice any well-formed `Origin` passes; only the `tenant_session`
  cookie's `SameSite=Lax` keeps cross-site pages from opening an
  authenticated socket. Hub follow-up D6, not part of this plan.)
- The proxy also accepts unencrypted request frames ("backward
  compatibility"). The native client never sends one.

### 2.2 How the web console signs in

`console/src/shared/store/auth.ts`, `login`:

1. `TenantPortalService.TenantLogin` over the (anonymous) socket with
   `email, password, totp_code, remember_me, fingerprint, session_id,
   captcha_answer, passkey_assertion`. Answers can ask for a TOTP/SMS/
   WhatsApp code (`requires_totp`, `two_fa_method`, `two_fa_phone_last4`),
   a math CAPTCHA (`captcha_required`, `captcha_challenge{problem_id,
   image_base64}`, an SVG) or a passkey (`requires_passkey`,
   `passkey_options` = WebAuthn request options JSON).
2. On success the proxy **authenticates the same socket in place**
   (`session.SessionToken`, `session.TenantID` set in the `TenantLogin`
   case). Authenticated RPCs work on that socket at once. The Redis event
   subscription is **not** started by this; it starts only on an upgrade
   that carries the cookie.
3. `POST /api/session` (JSON; CSRF check requires same-host `Origin` or
   `Referer`) with `grpc_session_token` and `remember_me`. The portal
   re-validates the token with the hub, creates a portal session (8 h, or
   30 days with `remember_me`) and sets `tenant_session` (HttpOnly) plus the
   account-jar cookies.
4. `POST /api/logout` with `{"all": false}` signs out one account.

### 2.3 Can a signed-in device open a console session without a login?

**No, not today.** Checked paths:

- The claim flow (`/api/agent/claim-wait`, `claim-config`) returns a tunnel
  configuration only. It is authenticated by the shared agent cipher
  signature plus the public key in the query. That proves "a Wantastic
  agent", not possession of the device's private key, so it must never be
  extended to mint console sessions as it is.
- The OAuth2 PKCE token endpoint (`handleAuthorizationCodeToken`) does
  return a `portal_session_token` (used by `/api/device-handoff?t=` to log a
  browser in), but it registers a new device through Auth0 and the Mac app
  does not use that flow.

A "device key → console session" feature would need a new hub/portal
endpoint with proof of possession (a challenge signed with the device's
WireGuard/X25519 key or a separate Ed25519 key kept in the Keychain) and a
scoped, short-lived session. It also widens the blast radius of a stolen
device key to full account administration. It is an owner decision (D1),
not part of Phase 1.

### 2.4 Guideline 4.8 (Sign in with Apple)

The console's login is the account's own email and password, with TOTP,
SMS/WhatsApp code or passkey as a second factor (`Login.svelte`). There is
no Google, Facebook or other third-party login button. Guideline 4.8
applies only to apps that use a third-party or social login service, so the
native sign-in as planned **does not require Sign in with Apple**. It would
become required if a third-party login (for example an Auth0 social
connection, which the agent device flow uses) were offered in the app.
Keep the native sign-in to email + password + second factor.

### 2.5 The method allow-list versus what is enforced

`tenantValidationConfig()` lists allowed services and methods, but the
tenant proxy **never calls `ValidateMessage`** (only
`validation_wisp_test.go` does). The effective gate is the `switch` in
`handleMessage` and each service handler's `case` list plus their
`session.TenantID` and share-permission checks. The list and the dispatch
differ: `ListTenantPeers`, `GetTenantPeer` and friends are listed under
`TenantPortalService` by design (the comment says consoles send them as
`TenantPeerService`, which is what is dispatched); the real gaps are
`ChangePassword`, `SetupTOTP`, `VerifyTOTP`, `DisableTOTP`,
`UpdateTenantPeerNotes` and `SetPeerNotification` (dispatched, not listed)
and `BatchUpdatePeers` (listed) versus `BatchUpdateTenantPeers`
(dispatched). **The native RPC map in section 6 uses the
service/method pairs the web console actually sends.** (Hub follow-up for
the lead, not part of this plan: either enforce the validator or delete it.)

Also noticed: the web console's "resend code" calls
`TenantPortalService.ResendTOTP`, which no handler dispatches; the
dispatched method is `Send2FACode`. The native app uses `Send2FACode`.

### 2.6 Response encoding (affects every Swift model)

Replies come from two encoders:

- `protoResponse` → `protojson` with `UseProtoNames`: snake_case keys,
  **int64/uint64 as JSON strings**, `Timestamp` as an RFC 3339 string,
  zero values omitted.
- `successResponse` → Go `encoding/json` on the generated structs: int64 as
  numbers, `Timestamp` as `{"seconds","nanos"}`, zero values often present.

The web types hedge (`generated_at_ms?: number | string`). Swift models
must decode leniently: a `FlexInt64` that takes a number or a numeric
string, a `FlexDate` that takes RFC 3339 or `{seconds,nanos}`, and every
field optional with a default. A strict decoder turns into
`ConsoleError.badReply` on the first such field.

## 3. Auth and session design (native)

### 3.1 Sign-in (Phase 1)

1. Open `/ws` with `Origin: https://console.wantastic.app`,
   `User-Agent: Wantastic/<version> (macOS <version>; native)` (the proxy
   records it per session and `ListTenantSessions` shows it), and no cookie.
2. Native form: email, password, "Keep me signed in" (on by default; sets
   `remember_me`). Call `TenantLogin`. `fingerprint`: a random value made
   once and kept in the Keychain.
3. Second factor:
   - `requires_totp`: code field; for `sms`/`whatsapp` show
     "sent to •••• last4" and a "Send again" button (`Send2FACode` with the
     channel; verify on staging whether it needs `tenant_id` before login,
     otherwise re-send by calling `TenantLogin` again without a code).
   - `captcha_required`: show the SVG from `captcha_challenge.image_base64`
     and an answer field; resend `TenantLogin` with `session_id` and
     `captcha_answer`. [VERIFY: `NSImage(data:)` with SVG data on macOS 14;
     if it does not render, rasterise with a small SVG-to-path renderer or
     show the problem in a `WKWebView` limited to that image.]
   - `requires_passkey`: native passkeys need the Associated Domains
     entitlement `webcredentials:console.wantastic.app` and an
     `apple-app-site-association` file served by the portal at
     `https://console.wantastic.app/.well-known/apple-app-site-association`
     listing `7R6PNABZ7H.app.wantastic.mac`. Neither exists today. Phase 1:
     the passkey step shows "Finish signing in with your passkey in the
     browser" and opens the web console; native passkeys come in Phase 2
     (needs a portal change, deploy and a provisioning profile with the
     Associated Domains capability).
4. On success the socket is already authenticated. Then `POST /api/session`
   from an **ephemeral** `URLSession` (no shared cookie storage) with
   `Origin` set, `remember_me: true`. Read `tenant_session` from the
   response's `Set-Cookie` (`HTTPCookie.cookies(withResponseHeaderFields:
   for:)`), store it and `expires_at` in the Keychain (service
   `app.wantastic.mac.console`, accessible after first unlock, not synced).
5. Reconnect `/ws` with `Cookie: tenant_session=<token>` so the account's
   live events start (section 2.2, step 2).

### 3.2 Session reuse

- At window open: token in Keychain and not expired → connect with the
  cookie. The `key_exchange` frame carries `tenant_id` when the cookie was
  valid; no `tenant_id` means the session is gone → clear the token and
  show sign-in.
- An RPC error "Your session has expired. Please sign in again." (the
  proxy's sanitised text) → same.
- Sign out: `POST /api/logout` `{"all": false}` with the cookie, then clear
  the Keychain item. Signing out of the console does **not** sign the Mac's
  tunnel out (they are separate; the window says so).

### 3.3 The console account and the tunnel account

The Mac's tunnel is claimed into one account; the console can be signed
into another (for example a teammate's shared network or a second account).
The Overview shows "This Mac" only when the Mac's public key is in the
signed-in account's device list, and otherwise a note "This Mac belongs to
another account". Multi-account switching (the web's account jar,
`/api/accounts*`) is Phase 8.

### 3.4 Passwordless accounts

`GetTenantAccountResponse.passwordless` marks accounts that have no
password (Auth0 sign-in only). They cannot use `TenantLogin`. Phase 1 shows
"This account signs in through the browser" with "Set a password" (the
public `RequestPasswordReset` → `VerifyResetCode` → `ResetPassword` flow,
which can be native) and "Open console in browser". Owner decision D2
whether to add a browser hand-off (`ASWebAuthenticationSession` plus a new
portal endpoint returning a one-time code exchanged for a session) instead.

## 4. Client architecture

### 4.1 Packages

New SwiftPM targets in `apple/Package.swift`, no change to the tunnel:

- `WantasticKit` (exists): `ConsoleClient`, `SessionCipher`, plus
  `URLSessionConsoleTransport`, `ConsoleEvents`, `FlexInt64`/`FlexDate`.
- `WantasticConsoleAPI` (new): `PortalAPI`, one typed `async throws`
  function per RPC (the Swift twin of Android's `PortalApi.kt`), the
  Codable models, `SessionStore` (Keychain), `ConsoleHTTP` (`/api/session`,
  `/api/logout`), and the last-good response cache.
- `WantasticConsole` (new): SwiftUI views and the `@Observable` stores.
  Depends on `WantasticConsoleAPI` and `WantasticControl` (for "this Mac"
  and the local exit-node/local-access state).
- The app target adds `WantasticConsole` to its dependencies in
  `project.yml` (the only `project.yml` change; regenerate with xcodegen).

### 4.2 Changes to `ConsoleClient`

- A real transport over `URLSessionWebSocketTask`, built from a
  `URLRequest` carrying `Origin`, `User-Agent` and (when signed in)
  `Cookie`. URLSession answers the proxy's websocket pings itself.
- Mark the channel ready on `key_exchange_complete`, not on sending the
  client key. Today `completeKeyExchange` sets `cipher` before
  `await transport.send(reply)`, so a call that runs during that await can
  seal and send before the proxy has the client key (the proxy then answers
  "Encryption not enabled"). Low odds, cheap to close.
- `events: AsyncStream<ConsoleEvent>` for unsolicited sealed frames
  (`peer_event`, `peer_status`, `topology_event`, `links_event`, `event`).
- `send(control:peerID:)` for the plain `subscribe_*`/`unsubscribe_*`
  frames.
- Reconnect with backoff (1, 2, 5, 10, 30 s, jitter) on `connectionLost`;
  a reconnect is a new key exchange and new cipher; subscriptions are
  replayed; in-flight calls fail with `connectionLost` and the store retries
  idempotent reads once.
- Expose `tenantID` from the `key_exchange` frame.

### 4.3 State management

- One `@MainActor @Observable final class ConsoleSession` per window:
  connection state (`connecting`, `ready`, `signedOut`, `offline`,
  `reconnecting`), the signed-in identity, the `PortalAPI`.
- One `@MainActor @Observable` store per area: `OverviewStore`,
  `DevicesStore`, `DeviceDetailStore(peerID)`, `AccountStore`,
  later `TopologyStore`, `AccessStore`, `BillingStore`, `WUSPStore`.
  Each has `phase: Loadable<Value>` (`idle`, `loading`, `loaded(value,
  fetchedAt)`, `failed(error, last: value?)`), `refresh() async`, and
  consumes `ConsoleSession.events` in a `.task` tied to the view.
- Views start work with `.task(id:)`, so leaving a screen cancels its calls.
  No Combine, no `ObservableObject`. Everything crossing actors is
  `Sendable` (Swift 6 strict concurrency).
- Device lists are keyed by peer `id` (`ForEach(peers, id: \.id)`), never by
  name, IP or other reported values (same rule as the web console's
  `oltKeys` guard).

### 4.4 Cache and offline

- Last good response per call (method + request hash) on disk in the App
  Group container under `console-cache/<tenant>/`, written atomically,
  deleted on sign-out and on account deletion. The cache holds what the
  screens show (device names, IPs, stats); it stays inside the sandbox
  container and is never synced.
- Offline (no network or the socket down; the console is a public host, so
  the tunnel being down does not matter): screens render the cache with a banner "Offline · showing data from
  <relative time>"; write actions are disabled with a tooltip.
  - As built: a window opened offline uses the account of the stored
    session (`ConsoleConnection.open(token:knownTenant:)`) to find its
    cache until a key exchange names the account, so the cached screens
    show at once rather than an error.
  - A read made while the socket is already reconnecting waits 3 s at most
    (`LivePortalAPI` `offlineWait`); calls waiting on a connect that failed
    are failed at once.
  - Disabled while offline, with the tooltip "Unavailable while offline.
    Reconnect to make changes." (`conn.offlineWrites`): rename, remove
    (menu, toolbar and ⌘⌫), notes edit/save, the offline alert toggle,
    Ping, and "Delete account…" with its confirm button.
- Errors: the proxy's sanitised message is shown as is (it is written for
  users). A method this server does not have (the proxy's generic error or
  `METHOD_UNAVAILABLE`) offers "Open in browser" instead; for account
  deletion see section 7.

## 5. Information architecture (macOS HIG)

### 5.1 Window

- Opened by the tray item "Open Wantastic…" (new, above "Open console",
  which stays as "Open console in browser"), and by `⌘0` while the app is
  active. One window; a second open brings it to front.
- The app is `LSUIElement` (menu-bar only). While the window is open the
  app switches to `NSApp.setActivationPolicy(.regular)` (Dock icon, main
  menu, ⌘-Tab) and back to `.accessory` when it closes. Owner decision D3
  if a Dock icon while the window is open is not wanted.
- `NSWindow` hosting a SwiftUI `NavigationSplitView` (the app uses an
  `NSApplicationDelegate`, not the SwiftUI `App` lifecycle; keep it).
  Minimum 900 × 600, frame autosaved.
- Toolbar: refresh (⌘R), search (⌘F, filters the current list), "Open in
  browser" (⌥⌘O) for the current page, account menu.
- Menu bar while active: File (Close ⌘W), Edit, View (sidebar ⌃⌘S),
  Window, Help (links to support and privacy).

### 5.2 Sidebar

1. **Overview**
2. **Devices** (list; selecting a device opens Device detail in the
   content column, with its sections as a segmented control: Overview,
   Information, and later WUSP pages)
3. **Topology** (Peers / Topology map and link cards)
4. **Exit nodes**
5. **Local access**
6. **Access control**
7. **Account** (profile, security, sessions, Delete account)
8. **Billing** (status only)

Sections not built yet are shown with an "Opens in browser" accessory and
open the web page, so the sidebar is complete from Phase 1 on.

## 6. Data and RPC map per screen

Service and method names are the ones the web console sends (section 2.5).

| Screen | Reads | Writes | Live |
|---|---|---|---|
| Sign-in | — | `TenantPortalService.TenantLogin`, `Send2FACode`; HTTP `POST /api/session`, `POST /api/logout`; public reset `RequestPasswordReset`, `VerifyResetCode`, `ResetPassword` | — |
| Overview | `TenantPortalService.GetTenantDashboardSummary` (counts, bytes, fleet uptime as in `GetTenantFleetUptime`, last 18 activity items, 24 h sessions, subscription, relay rate) | — | `peer_event`/`peer_status` update online counts |
| Devices | `TenantPeerService.ListTenantPeers` | `UpdateTenantPeer` (rename, tags), `RemoveTenantPeer`, `BatchUpdateTenantPeers` | `peer_event` status changes |
| Device detail (basic) | `TenantPeerService.GetTenantPeer`, `GetTenantPeerStats` | `UpdateTenantPeer`, `UpdateTenantPeerNotes`, `SetPeerNotification`, `RemoveTenantPeer`, `PingTenantPeer` | `subscribe_peer` while open |
| Device detail: WUSP | `WUSPService.ListDeviceStates`, `GetDeviceState`, `GetSupportedDM`, `GetSupportedProtocol`, `ListSnapshots`, `GetSnapshot` | `SendSet`, `SendOperate`, `SendAdd`, `SendDelete`, `CreateSnapshot`, `SyncDeviceState` — only from an explicit user action with a confirmation | `subscribe_wusp` while open |
| Add device | `TenantPortalService.ListEnrollmentTokens` | `AddTenantPeer`, `TenantPeerService.GetTenantPeerConfig` (QR), `CreateEnrollmentToken`, `DeleteEnrollmentToken` | claim events |
| Topology | `TenantPortalService.GetTenantTopology`, `GetTenantLinks`, `GetTenantCellularTower` | `SetTenantTopologyLocation`, `SetTenantLinkAntenna` | `topology_event`, `links_event` |
| Exit nodes | `ListTenantPeers` (exit-capable devices); local core state through `WantasticControl` | `TenantPortalService.AssignExitNode`; this Mac's choice through the core (`exitnode.*`) | `peer_event` |
| Local access | this Mac through the core (`localaccess`); other devices from `GetTenantPeer` | this Mac through the core | — |
| Access control | `GetTenantACLSettings`, `ListTenantPeerGroups`, `ListTenantGroupLinks`, `GetTenantAccessMatrix`, `GetTenantACLRules`, `CheckTenantAccess`, `GetTenantCompilationStats` | `SetTenantACLSettings`, `Create/Update/Delete/CloneTenantPeerGroup…`, `Create/Update/Delete/Clone/ReorderTenantGroupLink(s)`, `SetTenantGroupLinkEnabled`, `SetTenantPairAccess`, `Add/RemoveTenantACLRule`, `CompileTenantGroups` (all `TenantPortalService`) | — |
| Account: profile | `TenantPortalService.GetTenantAccount` | `UpdateTenantProfile`, `ChangePassword` | — |
| Account: security | `GetTwoFASettings`, `ListPasskeys`, `ListTenantSessions`, `GetAlertRecipients` | `SetTwoFAMethod`, `SetupTOTP`, `VerifyTOTP`, `DisableTOTP`, `Begin/FinishPasskeyRegistration`, `RenamePasskey`, `DeletePasskey`, `DeleteTenantSession`, `SetAlertRecipients` | — |
| Account: delete | `GetTenantAccount` (`own_email`, `passwordless`) | `TenantPortalService.DeleteTenantAccount` `{password, confirm_email}` | socket closes ~3 s after success |
| Billing (status) | `TenantBillingService.GetSubscriptionStatus`, `GetBillingHistory` (read only) | none in the app | — |

Rules carried from the product decisions:

- **Access control** follows the policy model: device carve-out → custom
  links → tag-mesh → untagged-mesh. The device↔peer carve-out is shown as
  always allowed and is never offered as something to block.
- **Overview uptime %** skips days with no data (no handshake history)
  instead of counting them as down: average the `bars` whose `score` is not
  `-1` rather than trusting `overall_percent` until the hub's widget bug is
  fixed.
- **WUSP pages are passive**: no timed scans, spectral captures, vendor SET
  commands or mesh-console use; reads only, writes only on a user action.
- **Billing**: status and history only; no plan change, checkout, Stripe
  portal link or call to action to buy outside the app (3.1.3(f)).

## 7. Account deletion (5.1.1(v))

- Location: Account → "Delete account…" (destructive style, last row).
- Sheet: what is erased (the web's `accountDeletionI18n.ts` text, reused
  word for word in the five languages), a field "Type <own_email> to
  confirm", and "Current password" unless `passwordless`. Buttons "Keep my
  account" (default, Escape) and "Delete account permanently" (destructive,
  enabled only when the email matches case-insensitively and the password
  is not empty).
- Server rules (`tenant_proxy.go` `DeleteTenantAccount` case and
  `account_deletion.go`): needs an authenticated socket; always deletes the
  session's **own** account, never a focused shared network; 5 password
  attempts per 15 minutes, shared with Change password (the reply is
  `RATE_LIMIT_EXCEEDED` with `retry_after`; show the wait); on success all
  portal sessions and API keys of the account end and the socket closes
  after about 3 s.
- Refusals (as built): the hub answers a wrong password with
  `success: false, message: "Incorrect password"` and a mismatched email
  with `"The email does not match this account"` (`account_erasure.go`), as
  a normal reply, not an error code. The sheet shows "Incorrect password." /
  "The email does not match this account.", clears the password and does
  **not** offer the web console (it would refuse the same way). The web
  console's deletion page is offered only when this server cannot do it:
  the proxy's generic error (unknown method on an old portal, `Unimplemented`
  on an old hub), `METHOD_UNAVAILABLE`, an unreadable reply or no
  connection. Rate limits show the wait; other server reasons (billing
  unavailable, try again) are shown as is.
- After success, in this order: clear the console token and cache; if the
  Mac's tunnel belongs to the deleted account (its public key was in the
  account's device list), disconnect the tunnel and remove the core's
  `config.conf` **and the claim key it signed in with
  (`device-claim-key.json`)**: that key is the device key the hub has just
  revoked on every hub, so the tunnel can never work again and keeping it
  would leave "Log in" offering a dead key. The tray returns to the claim
  flow ("Log in") with a new claim key. Owner decision (2026-12-03): yes,
  delete the claim key too. Then show "Your account was deleted." with a
  link to the privacy contact.
- Removing a device from the Devices table or its page asks for
  confirmation; when the device is this Mac (its public key is the
  tunnel's), the confirmation says so: removing it revokes its VPN keys and
  this Mac's tunnel stops working.
- **Deployment status:** the server side is commit `47cefb12` on branch
  `wantastic.app` of ISPApp-TunnelHub, pushed (`origin/wantastic.app` is at
  `47cefb12`). It is **not** on `enterprise` and no tag contains it.
  Whether it is deployed to production could not be checked from here (no
  production access). Treat it as **not deployed** until the lead
  confirms. It needs both the hub (`internal/grpc/account_erasure.go`,
  migrations) and the portal (`tenant_proxy.go`) deployed. Until then the
  native call fails (unknown method / refused); the sheet then shows "Delete
  your account in the console" and opens the web console's Accounts →
  Profile page, which has the same feature once deployed.

## 8. Accessibility

- Every control has an accessibility label; icon-only buttons get
  `.help` and `.accessibilityLabel` from the catalog.
- Online/offline is never colour only: a symbol plus text ("Online",
  "Offline 3 h").
- Full keyboard use: sidebar and lists navigable with arrows, Return opens,
  ⌘⌫ removes a device (with confirmation), Escape closes sheets, focus
  moves to the first field of each sheet.
- Dynamic type is not on macOS, but text uses system text styles; layouts
  are tested at the largest "Text size" in Accessibility settings and with
  "Increase contrast" and "Reduce motion" (no animated charts then).
- Charts (`Swift Charts`) carry `accessibilityChartDescriptor` with the
  values, so VoiceOver reads uptime and traffic.
- VoiceOver rotor headings on each section; lists expose rows as
  "Name, online, 10.x.y.z".

## 9. Localisation

- Languages: en (base), fr, ar, es, de, the tray's five. Language choice
  reuses `resolveLanguage` (`WANTASTIC_LANG`, then the system list, then
  English) from `Strings.swift`, so tray and window always agree.
- Strings in a String Catalog (`Localizable.xcstrings`) inside
  `WantasticConsole`, with keys named like the web console's
  (`ui.accountDelete.title`, …) so translations can be copied from
  `console/src/lib/consoleLocales/*.ts` and `shared/i18n/*.json`. A parity
  test (like `CatalogParityTests`) checks every key exists in all five.
- Arabic: `.environment(\.layoutDirection, .rightToLeft)` follows the
  resolved language; directional SF Symbols use their automatic mirroring;
  numbers, IP addresses, keys and units are wrapped in left-to-right
  isolates so they do not reorder.
- Dates and sizes through `Date.FormatStyle` / `ByteCountFormatStyle` in the
  resolved locale; plurals through the catalog's plural variants.

## 10. Security notes

- The console token is a bearer credential for the whole account: Keychain
  only, never in `UserDefaults`, logs or the cache.
- `os.Logger` lines never contain tokens, ciphertext, emails or passwords;
  RPC names and durations are fine (`privacy: .public` only for those).
- The window refuses to open on an unaccepted data declaration (same gate as
  the tray).
- `WANTASTIC_CONSOLE_URL` (staging or local portal) is honoured by Debug
  builds only (`#if DEBUG` in `ConsoleEndpoints.resolve`). A Release build
  always talks to `https://console.wantastic.app`, so no environment
  variable can send the password or the session cookie elsewhere.
- Public API only: the CAPTCHA's WKWebView fallback uses
  `underPageBackgroundColor` and a transparent page, no KVC on private keys.
- The session token is kept in the data protection keychain (readable after
  first unlock, this device only); `kSecAttrAccessible` is set only there.
  The file keychain is a fallback for unsigned builds and gets no
  accessibility attribute (it can refuse it with `errSecParam`).
- Certificate pinning: not planned (the web console does not pin; system
  trust is the baseline). Owner decision D5 if wanted.

## 11. Test strategy

- **Crypto and framing** (`WantasticKitTests`): existing cipher vectors plus
  the hub's `internal/crypto/session_keys.go` vectors; event frames reach
  `events`; replies are matched by id; ready only after
  `key_exchange_complete`; reconnect makes a new cipher.
- **Transport**: a local websocket test server (Network.framework
  `NWListener` with the websocket protocol) checks the upgrade carries
  `Origin`, `User-Agent` and `Cookie`.
- **Models**: decode recorded replies for every Phase-1 RPC in both
  encodings (protojson strings/RFC 3339 and encoding/json numbers/
  `{seconds,nanos}`), captured from staging, stored as fixtures with
  identifiers replaced.
- **Stores**: `PortalAPI` behind a protocol; stores tested with a fake that
  returns fixtures, errors and delays (loading → loaded, failure keeps last
  value, cancellation on leaving a screen, event updates a row by id).
- **Sign-in state machine**: every `TenantLogin` answer shape (TOTP, SMS,
  CAPTCHA, passkey, bad password, rate limit) to the next screen.
- **Deletion**: email mismatch keeps the button disabled; passwordless
  hides the password; rate-limit text; success clears Keychain, cache and,
  for the Mac's own account, calls the tunnel teardown (fake controller).
- **Localisation**: catalog parity across five languages; an RTL snapshot
  of the sidebar and the deletion sheet.
- **UI smoke**: `xcodebuild test` of the app with a UI test that opens the
  window against the fake API (no network).
- All of it runs with `cd apple && swift test` except the UI smoke, which
  needs the Xcode project (`-derivedDataPath /tmp/wantastic-dd-console`,
  deleted afterwards). Nothing contacts production; live checks use staging
  or a local portal.

## 12. Phases

Numbered to line up with the Android plan's C0–C10
(`docs/android-rebuild-plan.md` section 4.2), so both apps grow together.

| Phase | Content | Server dependency |
|---|---|---|
| **N0 Foundation** | Real transport, events, subscribe frames, ready on `key_exchange_complete`, reconnect, `FlexInt64`/`FlexDate`, `PortalAPI` skeleton, cache, Keychain `SessionStore`, window shell and sidebar with browser fallbacks | none |
| **N1 = Phase 1** | Sign-in/session, Overview, Devices list, Device detail (basic), Account with Delete account (section 13) | `47cefb12` deployed for in-app deletion |
| N2 Account and security | Profile edit, change password, 2FA methods, TOTP setup, sessions, alert recipients, native passkeys (sign-in and management) | AASA file on the portal; Associated Domains entitlement |
| N3 Exit nodes and local access | This Mac through the core; others through `AssignExitNode` | none |
| N4 Access control | Settings, groups, links, matrix, pair access, check access (policy-model order; carve-out never blockable) | none |
| N5 Topology and links | Map (MapKit; no key needed on Apple platforms), link cards, cellular tower, locations | none |
| N6 WUSP device pages | Overview, interfaces, radios, mesh, cellular, OLT/ONU, snapshots — passive | none |
| N7 Add device and enrollment | Tokens, add device, config QR | none |
| N8 Team and multi-account | Shares, invites, accessible accounts, `SelectShare`/`DeselectShare`, account switching | none |
| N9 Billing status | `GetSubscriptionStatus`, history; no purchase | 3.1.3 decision |
| N10 Remote tools, Ask AI | Web SSH / Winbox / port scan / Copilot, if the owner wants them native | — |

Each phase ships behind the window's sidebar entry; until a phase lands its
entry opens the web page.

## 13. Phase 1, precisely

N0 is the first half of Phase 1 (nothing visible works without it), so
Phase 1 = N0 + N1:

**In scope**

1. `URLSessionConsoleTransport` (`Origin`, `User-Agent`, optional `Cookie`),
   `ConsoleClient` events stream, plain `subscribe_peer`/`unsubscribe_peer`
   frames, readiness on `key_exchange_complete`, reconnect with backoff,
   lenient decoding (`FlexInt64`, `FlexDate`).
2. Sign-in: email, password, keep-me-signed-in; TOTP and SMS/WhatsApp code
   (resend with `Send2FACode`); math CAPTCHA; passkey second factor falls
   back to the browser; passwordless accounts get "Set a password" (native
   reset flow) or "Open in browser". `POST /api/session` (ephemeral
   session, `Origin` header, `remember_me: true`), token in Keychain,
   reconnect with the cookie, `POST /api/logout`. No Sign in with Apple
   (not required, section 2.4).
3. Window: tray item "Open Wantastic…", activation-policy switch,
   `NavigationSplitView` with the full sidebar; unbuilt sections open the
   web page.
4. Overview: `GetTenantDashboardSummary` — devices online/total, traffic,
   fleet uptime (skipping no-data days), recent activity, subscription
   tier/status as text; live online count from `peer_event`; "This Mac"
   card when the Mac is in this account.
5. Devices: `TenantPeerService.ListTenantPeers`; table (name, status,
   VPN IP, OS/family, last seen, tags) keyed by peer id; search; sort;
   live status from `peer_event`; context menu: Rename
   (`UpdateTenantPeer`), Copy IP, Remove (`RemoveTenantPeer`, confirmation),
   Open in browser.
6. Device detail (basic): `GetTenantPeer`, `GetTenantPeerStats`; name,
   status, IPs, endpoint and country, client type, created/last seen,
   traffic, notes (read; edit through `UpdateTenantPeerNotes`), offline
   notification toggle (`SetPeerNotification`), Ping (`PingTenantPeer`),
   Rename, Remove; `subscribe_peer` while open. WUSP, Winbox, SSH, tools and
   backups are "Open in browser" links.
7. Account: `GetTenantAccount` (name, email, plan, device count/limit,
   2FA method, last login), Sign out, and **Delete account** as in
   section 7, including the tunnel teardown when the Mac belongs to the
   deleted account and the browser fallback while `47cefb12` is not
   deployed.
8. Billing row shows plan and status from `GetSubscriptionStatus` (read
   only).
9. Localisation (five languages, RTL), accessibility (section 8), tests
   (section 11) for everything above.

**Out of Phase 1**: native passkeys, profile/password/2FA editing, sessions
list, exit nodes, local access, access control, topology, WUSP, add device,
team, multi-account, billing history, remote tools, Ask AI.

**Done when**: `cd apple && swift test` passes; a Debug build into
`/tmp/wantastic-dd-console` signs in against staging (or a local portal)
with a password account and a TOTP account, shows Overview, Devices and a
device's detail, live-updates a device going offline, and deletes a staging
test account end to end (tunnel back to "Log in"); the derived data is
deleted afterwards; `/Applications/Wantastic.app` is not touched by the
test build.

## 14. Owner decisions

- **D1** Device-key console sessions (section 2.3): build a
  proof-of-possession endpoint so a claimed Mac opens the console without a
  password, or keep password sign-in only. Recommended: password sign-in
  for 1.0; revisit with a scoped, short-lived, read-mostly session.
- **D2** Passwordless (Auth0-only) accounts: native "Set a password" only,
  or also a browser hand-off endpoint.
- **D3** Dock icon while the console window is open (recommended) or stay
  accessory-only.
- **D4** Ship Phase 1 in the first App Store build, or after 1.0 (the tray
  already passes review on its own; in-app deletion is the main reason to
  include it).
- **D5** Certificate pinning for the console host.
- **D6** Hub follow-ups found while planning (none needed for Phase 1):
  the unused method validator (section 2.5: enforce it and fix the list, or
  remove it); the websocket `CheckOrigin` that accepts any well-formed
  `Origin` (section 2.1: compare against the console's own hosts); the
  web console's `ResendTOTP` call, which no handler dispatches.
- **D7** (decided 2026-12-03: yes) After an in-app account deletion that
  signs this Mac out, also delete `device-claim-key.json`, not only
  `config.conf` (section 7).
