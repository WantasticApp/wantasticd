# Mac App Store listing: Wantastic for macOS

What goes into App Store Connect → the app record → **App Store** tab
(macOS) and **App Information**. Every text below was counted against the
App Store Connect limits on 3 Dec 2026. English (U.S.) is the primary
language; the other tray languages (fr, ar, es, de) can be added as listing
localizations later.

Related files: `review-notes.md` (App Review Information), `privacy-label.md`
(App Privacy), `checklist.md` (everything else).

## App Information

| Field | Value | Notes |
|---|---|---|
| Name (max 30) | `Wantastic` (9) | Must be unique on the store. If taken, fallback `Wantastic Private Network` (25). |
| Subtitle (max 30) | `Private network for devices` (27) | Alternatives: `Your devices, one private net` (29), `Private mesh network for Mac` (28). |
| Bundle ID | `app.wantastic.mac` | From `apple-signing-setup.md` §4. The extension is `app.wantastic.mac.tunnel`. |
| SKU | `wantastic-mac` | Internal only, never shown; cannot change later. |
| Primary language | English (U.S.) | |
| Primary category | **Utilities** | Where VPN and network clients usually sit. |
| Secondary category | **Developer Tools** *(owner choice, `checklist.md` "Open decisions")* | Or Productivity, or none. |
| Content rights | "Does not contain, show or access third-party content" | The app shows only the user's own network data. |
| Copyright | `2026 Wantastic LLC` | Apple's format: year then owner, no "©", no URL. See the mismatch note below. |
| Age rating | 4+ (expected), see the questionnaire below | |

### URLs

| Field | URL | State on 3 Dec 2026 |
|---|---|---|
| Privacy Policy URL (required) | `https://console.wantastic.app/privacy` | The route exists (`PublicPage.svelte`) but shows a three-paragraph placeholder, not `docs/legal/privacy-policy.md`. **Publish the full policy there before submitting.** The app links the same URL from the consent screen and About → Privacy Policy. |
| Support URL (required) | `https://console.wantastic.app/support` | **Does not exist yet.** It must reach a page with real contact details (hello@wantastic.app, privacy@wantastic.app, the postal address). Apple rejects support URLs that lead only to a sign-in page. |
| Marketing URL (optional) | `https://console.wantastic.app` | Optional. Leave empty if the console sign-in page is not a good landing page. |
| Terms (EULA) | `https://console.wantastic.app/terms` | Same placeholder state as `/privacy`; the app links it from About → Terms of Service. Enter it as a custom EULA in App Information → License Agreement, or link it from the description (done below). If left empty, Apple's standard EULA applies; `docs/legal/terms-of-service.md` §18 is written to sit on top of it. |

**Mismatch to resolve:** the legal drafts use `https://wantastic.app/privacy
[TO CONFIRM URL]` (`vpn-data-declaration.md`, `app-privacy-label.md`). This
pack uses `console.wantastic.app` as asked. Pick one host and update both the
drafts and this file; the URL must be the same in App Store Connect, the
description, the consent screen and the app's About menu.

**Copyright mismatch:** the repository `LICENSE` says "Copyright (c) 2026
ISPApp" (MIT) and the tray's About menu shows "License: MIT". The store
copyright is "Wantastic LLC". Either is legally possible (the store field
names who owns the app; the MIT notice stays as it is), but the owner should
confirm Wantastic LLC holds the rights to the code shipped in the app.

## Version information (macOS, version 1.0)

### Promotional text (max 170, editable without a new build)

```
Reach your own devices from anywhere over encrypted links: direct when possible, relayed when not. Use your own machines as exit nodes and reach your home or office LAN.
```

169 characters.

### Keywords (max 100 bytes, comma-separated, no spaces after commas)

```
vpn,mesh,private network,remote access,exit node,lan,homelab,tunnel,p2p,zero trust,home network
```

95 bytes. Rules applied: no words already in the name ("wantastic"), no
competitor or trademarked names (no "wireguard", "tailscale", "zerotier";
guideline 2.3.7), no plurals of words already present, and only things the
phase 1 Mac app does (2.3.7): "ssh" and "router" were removed, because the
app has no SSH client and router management is a console/agent feature,
not part of this app.

### Description (max 4000)

```
Wantastic connects your Mac to your own private network: the computers, servers, routers and other devices you add to your Wantastic account. Every device gets a private address, and every connection is encrypted with WireGuard.

DIRECT WHEN POSSIBLE
Your devices connect straight to each other whenever the networks between them allow it, so traffic takes the shortest path. When a direct path is not possible, Wantastic relays the encrypted traffic through its server. Relayed traffic is decrypted only in memory to forward it and is never inspected, logged or stored.

FROM THE MENU BAR
- Connect and disconnect with one click.
- See your network's address, traffic, latency and every device, with how each one is connected (direct or relay).
- Ping all your devices to check that they answer.
- Copy any device's address with a click.

EXIT NODES YOU CONTROL
Send your Mac's internet traffic through another device you own, for example a computer at home, and switch back to normal routing at any time. You can also let your Mac act as an exit node for your other devices. Exit nodes are always your own devices, never Wantastic servers.

REACH YOUR LOCAL NETWORKS
Share the local network your Mac is plugged into with the other devices of your private network, or reach the LANs your other devices share.

MORE THAN ONE NETWORK
Add several Wantastic accounts on the same Mac and switch between them from the menu.

WORKS ON DIFFICULT NETWORKS
If UDP is blocked, Wantastic falls back to an encrypted TCP/TLS connection automatically. When you change between Wi-Fi and Ethernet, it reconnects at once.

YOUR NETWORK IN A NATIVE WINDOW
Sign in to the Wantastic window with your account to see your network at a glance, rename and remove devices, keep notes, ping a device, check your plan, and delete your account.

BEFORE YOU START
You need a Wantastic account. Sign in from the menu: scan the code with your phone or open the sign-in page in your browser, then approve this Mac in the console. Wantastic is a private networking tool for your own devices; it is not an anonymity service.

PRIVACY
Wantastic collects only the account, device and connection data needed to run your private network; your traffic is never logged, sold or shared. Details: https://console.wantastic.app/privacy

Terms of Service: https://console.wantastic.app/terms

WireGuard is a registered trademark of Jason A. Donenfeld.
```

2408 characters. Choices made on purpose:

- The **Privacy** paragraph is the one-line version from
  `docs/legal/vpn-data-declaration.md`, with the URL changed to the console
  host. Guideline 5.4 asks for the data declaration in the app; having it in
  the description as well is what `compliance-gaps.md` #5 asks for.
- **No prices, plan names or "upgrade on our website" wording.** Paid plans
  are sold on the website (Stripe). Mentioning them in the listing or the app
  is a call to action for an outside purchase (guidelines 3.1.1 / 3.1.3). See
  the 3.1.3 decision in `checklist.md`.
- Every feature listed is in the phase 1 app (`apple/CONTRACT.md` goal: hub
  tunnel, P2P with TCP/TLS fallback, exit node use and offer, local access,
  ping, multiple accounts) plus the native console window that ships in this
  build (`apple/Sources/WantasticConsole`: in-app sign-in, Overview, Devices
  with rename/remove/notes/ping, Account with Delete account, read-only
  Billing). "Check your plan" is the only plan wording: no prices, plan names
  or upgrade text. Do not add Ask AI, topology maps or router telemetry until
  they ship in the Mac app.
- "WireGuard" appears with the trademark notice and only to say what the
  encryption is. The WireGuard trademark policy should be checked before
  launch [TO CONFIRM]; the keywords leave it out.

### What's New (version 1.0)

Not shown for a first version. Keep a one-line text ready for 1.0.1.

## Age rating questionnaire

Apple revised the questionnaire in 2025 (new 13+, 16+ and 18+ ratings and new
questions on in-app controls, capabilities, and medical or wellness topics).
The exact wording and order must be checked in App Store Connect on the day;
answer every question in the spirit below.

| Question area | Answer | Why |
|---|---|---|
| Violence (cartoon, realistic, prolonged/graphic) | None | No such content. |
| Sexual content, nudity, suggestive themes | None | |
| Profanity or crude humour | None | |
| Horror or fear themes | None | |
| Alcohol, tobacco or drug use or references | None | |
| Medical or treatment information; health and wellness topics | None / No | |
| Simulated gambling; contests; real-money gambling | None / No | |
| Mature or suggestive themes | None | |
| Unrestricted web access | **No** | No browsing: "Open console", "Log in in browser…" and the window's "Open in browser" open the user's default browser, outside the app. The Wantastic window's only web view draws the sign-in check image (an SVG from the hub, JavaScript off), not web pages. |
| User-generated content; messaging or chat with other users | No | Device names are set by the user for their own network only; nothing is shared with other users. |
| Advertising | No | No ads. |
| Parental controls; age assurance | No | |
| Made for Kids | No | |

Expected result: **4+**.

Note: the Terms of Service draft sets a minimum age of 18 [TO CONFIRM]. The
App Store age rating describes content, not who may hold an account, so 4+
and an 18+ service age are not in conflict; the 18+ rule is enforced by the
Terms. If the owner wants the store rating to say 18+, check whether App
Store Connect currently offers a way to raise the rating above the
questionnaire result; I could not confirm that it does.

## Pricing and availability (summary; see `checklist.md`)

- Price: **Free**, no in-app purchases (phase 1).
- Availability: all territories **except** those where a VPN app needs a
  licence Wantastic does not hold (at least **China mainland**). Owner and
  lawyer decision; guideline 5.4 requires licence details in the review notes
  for any such territory that stays selected. France: see the ANSSI note in
  `checklist.md`.
