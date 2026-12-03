# App Review notes: Wantastic for macOS

What goes into App Store Connect → the version → **App Review Information**.
Written for guideline **5.4** (VPN apps), **2.4.5** (Mac apps) and
**5.1.1** (data collection), with the sign-in and test steps a reviewer needs.

## Fields

| Field | Value |
|---|---|
| Sign-in required | **Yes**. Fill the demo account below. The same account signs in from the menu bar (browser approval) and in the app's own Wantastic window (email and password typed in the app). |
| User name | `[DEMO EMAIL]` (owner to create, see "Before submitting") |
| Password | `[DEMO PASSWORD]` |
| Contact first / last name | `[NAME]` |
| Contact phone | `[PHONE, with country code]` |
| Contact email | `[EMAIL]` (a monitored mailbox, e.g. hello@wantastic.app) |
| Notes | The text block below, max 4,000 characters. Counted on 3 Dec 2026 with the placeholders: 3171. The 3.1.3 sentence and the real names, IPs and contact details add roughly 100 to 250, so recount the final text before pasting and shorten the HOW TO TEST lines if it is over. |
| Attachment | Recommended: a 1 to 2 minute screen recording of steps 1 to 5 and the exit-node test on a real Mac. VPN apps often get a "we could not connect" rejection; a video answers it in advance. |

## Before submitting (owner)

The demo steps only work if these exist. None of them exists yet.

1. **Demo account** on production: `[DEMO EMAIL]` / `[DEMO PASSWORD]`, free
   plan, **with a password set** (not an Auth0-only login, or the in-app
   sign-in cannot be used), **no two-step sign-in, no passkey, phone already
   verified** (the reviewer cannot receive SMS or read an authenticator).
   Do not reuse a real customer's account. If you want the reviewer to see
   the in-app code step, enable authenticator (TOTP) 2FA on a second demo
   account and give its secret: `[DEMO 2FA EMAIL]` / `[DEMO 2FA PASSWORD]` /
   TOTP secret `[BASE32 SECRET]`; otherwise leave that line out.
1b. **Deletion test account**: `[DELETE-TEST EMAIL]` / `[DELETE-TEST
   PASSWORD]`, a throwaway account with one device, so the reviewer can try
   Delete account (5.1.1(v)) without destroying the demo account. Create a
   fresh one before every submission; deletion is immediate and final.
2. **`[REVIEW-EXIT NAME]`**: an always-on Linux device in the demo account
   with "Allow this device as exit node" on, on a **VPS with its own public
   IP, no NAT in front of it, and its WireGuard/P2P UDP listen port open to
   the internet**. Exit nodes never use the relay: the exit side drops
   internet-bound traffic from a peer it has no direct P2P path to
   (`internal/device/exitnode_guard.go`, `forwardable`: "direct P2P path is
   unavailable"), and the hub revokes the old hub-mediated exit setup
   (hub `internal/wg/userspace/wireguard-go/device/coordinator.go`,
   `HandleTUNControl` action 3). A public, un-NATed exit node lets a direct
   path form from almost any reviewer NAT. Note its overlay IP and public IP.
3. **`[REVIEW-LAN NAME]`**: an always-on device sharing a small LAN with
   local access on, and one host on that LAN serving a static page that says
   "Wantastic review LAN". Note the LAN prefix and the host IP.
   `[REVIEW-EXIT NAME]` and `[REVIEW-LAN NAME]` can be the same VPS if it
   offers both.
4. **Exit test needs UDP.** If Apple's review network blocks UDP (the app
   then falls back to TCP/TLS to the hub) or every punch fails, no direct
   path forms and the exit node carries no traffic; raising the relay limit
   does not change that. The client fails open: while the path is not
   direct it keeps normal routing (`internal/exitnode/classify.go`,
   `NextPhase` → standby), so the reviewer's Mac keeps its internet; only
   the "IP:" row does not change. The Notes say so, and the attached video
   should show the exit test working. The relay limit (250 kb/s on the free
   plan, privacy policy §4) matters only for the peer and LAN tests when
   their path is relayed. [Open decision in `checklist.md`: raise the relay
   limit on the demo account, or accept slow LAN pages.]
5. Check the steps yourself from a Mac that has never run Wantastic, on a
   network you do not control, the day before submitting.
6. **Account deletion live**: the in-app deletion needs hub commit
   `47cefb12` (branch `wantastic.app`) and the portal deployed. Until then the
   sheet falls back to the web account page, which still meets 5.1.1(v) but
   is not what the notes describe.
7. Confirm the console wording in step 4 of the sign-in below matches the
   console at that date. The order of the steps follows the build at
   `75baa36` (`apple/App/AppDelegate.swift`): the declaration window comes
   first and the menu-bar item only after Continue; the app runs
   `claim.wait` itself, so sign-in does not need the extension; the VPN
   configuration (and macOS's prompt) comes with the first start after the
   console approves the Mac, or the first Connect. Re-check if that code
   changes. The app is menu-bar only (`LSUIElement: true`).

## Notes (paste into the Notes field)

Placeholders in square brackets must be filled or removed before pasting.
The data sentences match the code as decided in Dec 2026 (no speed test or
LAN neighbour table in the Mac app, split DNS, no IP lookups by third
parties). The 3.1.3 sentence still depends on `checklist.md`, "Open
decisions".

```
WHAT THE APP IS
Wantastic connects this Mac to the user's OWN devices (computers, servers, routers) in a private WireGuard network. Menu-bar app. Not an anonymity VPN; no Wantastic-run exit servers.

PUBLISHER (5.4)
Wantastic LLC, enrolled in the Apple Developer Program as an organization.

HOW THE VPN IS BUILT (5.4, 2.4.5)
NEPacketTunnelProvider app extension via NETunnelProviderManager. Both targets sandboxed. No kernel extension, daemon, helper, subprocess or self-update.

WHAT TRAFFIC GOES WHERE
- Between the user's devices: direct when possible, end-to-end encrypted; otherwise relayed by our server, decrypted in memory only to forward it, never inspected, logged or stored. UDP blocked: same traffic over TCP/TLS 8291.
- Exit node: only the user's own device, only over a direct path, never relayed.
- DNS: only private-network names go to our server. With an exit node on, the tunnel is the default route and all DNS goes through it.
- IPv6-only networks: NAT64 (RFC 7050).

DATA (5.4, 5.1.1)
A data declaration screen comes first; nothing connects before Continue. About reopens it.
Collected: account details; this Mac's name, model, OS, time zone, network interfaces with IP and MAC addresses; public IP, connection times, traffic amounts (not contents). No speed test, LAN scan, processor, memory or uptime data.
We do not sell, use, or disclose to third parties any data for any purpose. No ads, analytics or tracking SDKs.
More > About: Privacy Policy, Terms, "Delete account..." (deletes in the app's window, else the web account page).
Remote management cannot reboot or reset the Mac; its file transfers stay in the app's container.
Privacy policy: https://console.wantastic.app/privacy

THE WANTASTIC WINDOW (More > Open Wantastic...)
In-app sign-in: email, password, then a code if the account has two-step sign-in. Overview; Devices (rename, remove, notes, ping); Account (sign out, Delete account); Billing (read-only). Other pages open in the browser.

ACCOUNT AND PURCHASES
No in-app purchases, prices, sign-up form or link to buy. Billing only shows the plan, its status and renewal date. [OWNER DECISION 3.1.3: wording, see checklist.md]

HOW TO SIGN IN
1. Open the app, read the data declaration, click Continue.
2. Menu-bar icon > "Log in in browser...", sign in with [DEMO EMAIL] / [DEMO PASSWORD], confirm adding this Mac.
3. Allow the VPN configuration. The menu shows "Connected".
4. More > Open Wantastic...: sign in with the same account.

HOW TO TEST
- Peers: [REVIEW-EXIT NAME] ([REVIEW-EXIT IP]) and [REVIEW-LAN NAME] ([REVIEW-LAN IP]); "Ping all peers": both answer.
- Exit node: choose [REVIEW-EXIT NAME]; "IP:" becomes [REVIEW-EXIT PUBLIC IP]. Needs UDP; otherwise routing stays normal (see video).
- Local access: open http://[REVIEW LAN HOST IP]/ in Safari: "Wantastic review LAN".
- Window: rename a device, ping it, view Billing.
- Delete account: sign out in Account, sign in as [DELETE-TEST EMAIL] / [DELETE-TEST PASSWORD], Account > Delete account. Not the demo account.

LICENSING
Not distributed where VPN apps need a licence Wantastic does not hold.

CONTACT
[NAME], [PHONE], [EMAIL] - reachable [HOURS, TIME ZONE].
```

### Data sentences (decided)

The three slots this file used to carry are resolved in code (`checklist.md`,
section 1, "Decided and built"): the Mac app runs no speed test and reads no
LAN neighbour table, only private-network names go to the hub, and the hub
no longer sends public IPs to anyone (no ipwho.is, no RDAP/registry
lookups; only its local DB-IP database). If any of them comes back, add its
sentence to the Notes and the matching clause to the consent screen, the
policy and the label.

## Why each paragraph is there

| Paragraph | Requirement it answers |
|---|---|
| Publisher | 5.4: VPN apps only from developers enrolled as an organization. Wantastic LLC is (`docs/legal/compliance-gaps.md`, "Already in place"). The seller name on the store must read "Wantastic LLC". |
| How the VPN is built | 5.4: VPN apps must use the NEVPNManager API family (`NETunnelProviderManager` is its packet-tunnel subclass). 2.4.5: sandboxed, no kernel extensions or launch daemons, no self-update. The core skips its updater when embedded (`internal/agent/agent.go`, `autoUpdate := … && !device.Embedded()`) and runs no subprocesses (`docs/embed-core-contract.md` §4). Since `75baa36` this includes sign-in: embedded builds take the device ID from a random ID in the App Group instead of `machineid`/`ioreg` (`internal/auth/deviceid.go`, `internal/embedcore/api.go`), and `TestEmbeddedRunsNoCommands` runs `claim.wait` and `config.from_claim`. |
| What traffic goes where | Reviewers ask where a VPN sends traffic. Matches `docs/legal/privacy-policy.md` §4 except DNS, which §4 does not mention yet (open decision). DNS sentence: `internal/device/embedded_dns.go` (`dns_match_domains`). Exit-node sentence: `exitnode_guard.go` (direct path required). NAT64 sentence (2.5.5): `internal/device/nat64.go`. |
| Data | 5.4: a clear data declaration on a screen before any use (`vpn-consent-screen.md`, built in `DataDeclaration.swift`) and a privacy policy that commits not to sell, use or disclose data (`privacy-policy.md` §1, wording still to align). 5.1.1(i)/(v): policy, terms and account deletion under About. 2.5.2/2.5.19: the management channel's transfers stay in the container (`usp.go` `checkTransferPath`) and its reboot/reset are refused (`usp.go`, `device.Embedded()`). |
| The Wantastic window | 2.1 / 2.3.1(a): every feature in the binary is disclosed. The window (`apple/Sources/WantasticConsole/`, opened from `TrayMenu.openConsoleWindow`) is a native client of the user's console with its own email/password/2FA sign-in (4.8 does not apply: only Wantastic's own accounts, no third-party or social login in the app). |
| Account and purchases | 3.1.1 / 3.1.3: explains why there is no in-app purchase. The Billing page (`BillingView` in `AccountView.swift`) is read-only and has no "Open in browser" (`ConsoleSection.billing.webPage == nil`); the app has no link to the web billing or sign-up page (`WebPage` has neither; `billingNeverLinksToAPurchasePage` test). Wording depends on the owner decision. |
| Sign-in and test steps | 2.1: the reviewer must be able to use every feature. The tunnel signs in by approving the Mac in the console (QR or browser); the Wantastic window signs in with the demo email and password typed in the app. The deletion test account covers 5.1.1(v) without losing the demo account. |
| Licensing | 5.4: licence information is required for any territory that needs a VPN licence and remains selected. |

## Things the reviewer may ask, and the answers

- **"The app asks to add VPN configurations."** Expected: that is macOS's
  prompt for `NETunnelProviderManager.saveToPreferences`. It appears after the
  data declaration, never before.
- **"Why does the app make network connections before I connect?"** Before
  Continue it makes none: `AppDelegate.swift` starts the tray (and with it
  the "IP:" row's lookup of `https://get.wantastic.app/cdn-cgi/trace`) and
  the sign-in only after `DataDeclaration.isAccepted()`. After Continue, the
  tray's public-IP lookup and the sign-in wait (`claim.wait` to the console)
  run before the first VPN connection; that is the sign-in the user asked
  for. Check it once with Little Snitch or `nettop` on the TestFlight build.
- **"Does the app collect local network information?"** Only this Mac's
  own interfaces and their IP and MAC addresses. It does not read the LAN neighbour table and
  runs no speed test (`privacy-label.md` D10, D11).
- **"Why does the binary reference fork/exec/ptrace?"** Those symbols come
  from the Go runtime that the core links. The core starts no process:
  `TestEmbeddedRunsNoCommands` runs it with every command on `PATH`
  replaced by a recording shim and fails on any call or fork.
- **Exit node "Allow this device as exit node"**: lets the user's own other
  devices send internet traffic through this Mac. It is off by default and
  only devices in the same account can use it.
