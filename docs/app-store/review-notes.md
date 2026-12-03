# App Review notes: Wantastic for macOS

What goes into App Store Connect → the version → **App Review Information**.
Written for guideline **5.4** (VPN apps), **2.4.5** (Mac apps) and
**5.1.1** (data collection), with the sign-in and test steps a reviewer needs.

## Fields

| Field | Value |
|---|---|
| Sign-in required | **Yes**. Fill the demo account below. |
| User name | `[DEMO EMAIL]` (owner to create, see "Before submitting") |
| Password | `[DEMO PASSWORD]` |
| Contact first / last name | `[NAME]` |
| Contact phone | `[PHONE, with country code]` |
| Contact email | `[EMAIL]` (a monitored mailbox, e.g. hello@wantastic.app) |
| Notes | The text block below, max 4,000 characters. Counted on 3 Dec 2026: 3,363 as written; 3,695 with the three decision slots filled with today's sentences; 3,322 with them deleted. The 3.1.3 sentence and the real names, IPs and contact details add roughly 100 to 250, so recount the final text before pasting. |
| Attachment | Recommended: a 1 to 2 minute screen recording of steps 1 to 5 and the exit-node test on a real Mac. VPN apps often get a "we could not connect" rejection; a video answers it in advance. |

## Before submitting (owner)

The demo steps only work if these exist. None of them exists yet.

1. **Demo account** on production: `[DEMO EMAIL]`, free plan, **no two-step
   sign-in, no passkey, phone already verified** (the reviewer cannot receive
   SMS). Do not reuse a real customer's account.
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
6. Confirm the console wording in step 4 of the sign-in below matches the
   console at that date. The order of the steps follows the build at
   `75baa36` (`apple/App/AppDelegate.swift`): the declaration window comes
   first and the menu-bar item only after Continue; the app runs
   `claim.wait` itself, so sign-in does not need the extension; the VPN
   configuration (and macOS's prompt) comes with the first start after the
   console approves the Mac, or the first Connect. Re-check if that code
   changes. The app is menu-bar only (`LSUIElement: true`).

## Notes (paste into the Notes field)

Placeholders in square brackets must be filled or removed before pasting.
The three bracketed sentence slots (`[DNS]`, `[SPEED TEST + LAN]`,
`[IP LOCATION]`) and the 3.1.3 sentence depend on `checklist.md`, "Open
decisions". **As written, the block does not yet match a decided product;
do not paste it until every bracket is resolved.**

```
WHAT THE APP IS
Wantastic connects this Mac to the user's OWN devices (computers, servers, routers) in a private WireGuard network. Menu-bar app, no Dock icon. Not an anonymity VPN; no Wantastic-run exit servers.

PUBLISHER (5.4)
Wantastic LLC, enrolled in the Apple Developer Program as an organization.

HOW THE VPN IS BUILT (5.4, 2.4.5)
- Tunnel: NEPacketTunnelProvider app extension (app.wantastic.mac.tunnel), not a system extension, configured with NETunnelProviderManager.
- Both targets sandboxed. No kernel extension, launch daemon, helper, subprocess, privilege escalation or self-update; updates only via the Mac App Store.

WHAT TRAFFIC GOES WHERE
- Between the user's devices: direct (peer to peer) when possible, end-to-end encrypted.
- Otherwise relayed by a Wantastic server, which decrypts each packet in memory only to forward it. Contents are never inspected, logged or stored.
- If UDP is blocked: the same WireGuard traffic over TCP/TLS (port 8291) to the Wantastic server.
- Exit node: only the user's own device, only over a direct peer-to-peer path, never relayed. Without one (e.g. UDP blocked) routing stays normal until a direct path is up.
- [DNS]
- Other internet traffic does not go through Wantastic servers.

DATA (5.4, 5.1.1)
A data declaration screen (what is collected and why, privacy policy link, Continue) comes first; nothing connects or installs before Continue. About reopens it.
Collected: account and device details, public IP and connection times, traffic amounts (not contents), and the device's network status shown in the user's console. [SPEED TEST + LAN] [IP LOCATION]
Used only to provide, secure and support the service. No ads, no analytics or tracking SDKs, no data sold.
Privacy policy: https://console.wantastic.app/privacy

ACCOUNT AND PURCHASES
The app has no in-app purchases and no sign-up form. Accounts are created at https://console.wantastic.app. [OWNER DECISION 3.1.3: wording to be confirmed, see checklist.md]

HOW TO SIGN IN (demo account)
1. Open the app. Read the data declaration and click Continue; the Wantastic icon appears in the menu bar.
2. Click it, then "Log in in browser...". The console opens in the default browser.
3. Sign in with [DEMO EMAIL] / [DEMO PASSWORD] (no two-step sign-in, no phone check).
4. The console asks to add this Mac to the account; confirm it.
5. Allow the VPN configuration when macOS asks. The menu shows "Connected" within seconds.

HOW TO TEST
- Connect / Disconnect: the first switch in the menu.
- Peers: [REVIEW-EXIT NAME] ([REVIEW-EXIT IP]) and [REVIEW-LAN NAME] ([REVIEW-LAN IP]) are always on. "Ping all peers": both answer.
- Exit node: in the Exit node submenu choose [REVIEW-EXIT NAME]; the "IP:" row changes to [REVIEW-EXIT PUBLIC IP] ([CITY, COUNTRY]). "Don't use an exit node" goes back. Needs UDP for a direct path; without one the entry's tooltip reads "Relayed right now: exit traffic starts once a direct path is up" and routing stays normal. See the attached video.
- Local network access: [REVIEW-LAN NAME] shares its LAN [REVIEW LAN PREFIX]. Open http://[REVIEW LAN HOST IP]/ in Safari; it shows "Wantastic review LAN".
- Disconnect, or Quit, removes the tunnel.

LICENSING
The app is not distributed in territories where VPN apps need a licence Wantastic does not hold.

CONTACT
[NAME], [PHONE], [EMAIL] - reachable [HOURS, TIME ZONE].
```

### Sentences for the bracketed slots

Each slot is an **open owner decision** (`checklist.md`). The text given is
what matches the code today (wantasticd `75baa36`, hub `84679569`). If the
owner keeps the flow, paste the sentence into its slot and add the same flow
to the consent screen, the policy and the label. If the owner turns the flow
off (and the change ships in the submitted build or hub), delete the slot.

| Slot | Decision | Sentence that matches today's code |
|---|---|---|
| `[DNS]` | DNS path (`privacy-label.md` mismatch 5) | `DNS: while connected, lookups go to the Wantastic server; names that are not the user's devices are forwarded, unlogged, to Cloudflare's public resolver 1.1.1.1.` |
| `[SPEED TEST + LAN]` | Speed test and LAN neighbour table (mismatches 1, 2) | `Also: a daily automatic speed test (speedtest.net servers see the Mac's public IP) and the addresses of other devices on the Mac's LAN.` |
| `[IP LOCATION]` | ipwho.is fallback (mismatch 12) | `The server may look up a public IP's approximate location with ipwho.is.` |

Only if all three decisions leave no third party (no Ookla, DNS not
forwarded to Cloudflare's public resolver, no ipwho.is) may "no data sold"
become "no data sold or shared".

## Why each paragraph is there

| Paragraph | Requirement it answers |
|---|---|
| Publisher | 5.4: VPN apps only from developers enrolled as an organization. Wantastic LLC is (`docs/legal/compliance-gaps.md`, "Already in place"). The seller name on the store must read "Wantastic LLC". |
| How the VPN is built | 5.4: VPN apps must use the NEVPNManager API family (`NETunnelProviderManager` is its packet-tunnel subclass). 2.4.5: sandboxed, no kernel extensions or launch daemons, no self-update. The core skips its updater when embedded (`internal/agent/agent.go`, `autoUpdate := … && !device.Embedded()`) and runs no subprocesses (`docs/embed-core-contract.md` §4). Since `75baa36` this includes sign-in: embedded builds take the device ID from a random ID in the App Group instead of `machineid`/`ioreg` (`internal/auth/deviceid.go`, `internal/embedcore/api.go`), and `TestEmbeddedRunsNoCommands` runs `claim.wait` and `config.from_claim`. |
| What traffic goes where | Reviewers ask where a VPN sends traffic. Matches `docs/legal/privacy-policy.md` §4 except DNS, which §4 does not mention yet (`privacy-label.md` mismatch 5). Exit-node sentence: `exitnode_guard.go` (direct path required). |
| Data | 5.4: a clear data declaration on a screen before any use (`vpn-consent-screen.md`, built in `DataDeclaration.swift`) and a privacy policy that commits not to sell, use or disclose data for other purposes (`privacy-policy.md` §3). The bracketed sentences are the flows in `privacy-label.md` mismatches 1, 2 and 12. |
| Account and purchases | 3.1.1 / 3.1.3: explains why there is no in-app purchase. Wording depends on the owner decision. |
| Sign-in and test steps | 2.1: the reviewer must be able to use every feature. The app signs in by approving the Mac in the console (QR or browser), not with a password field in the app. |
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
- **"Does the app collect local network information?"** With today's code,
  yes: the neighbour table and the daily speed test (`privacy-label.md` D10,
  D11). Owner decision (turn off or disclose) before submission; the answer
  must match the label and the Notes.
- **Exit node "Allow this device as exit node"**: lets the user's own other
  devices send internet traffic through this Mac. It is off by default and
  only devices in the same account can use it.
