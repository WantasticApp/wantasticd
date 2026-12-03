# Mac App Store submission checklist

Every step left between today (3 Dec 2026) and "Submit for Review" for
Wantastic for macOS. **[OWNER]** marks steps only the owner (Account Holder
karim@wantastic.app, or the lawyer through the owner) can do or decide.
**[ENG]** is engineering. **[VERIFY]** is something I could not confirm and
must be checked against Apple's current documentation or a real build.

Read with: `listing.md`, `review-notes.md`, `privacy-label.md`,
`PrivacyInfo.xcprivacy`, `vpn-consent-screen.md`, `screenshots.md`, the
signing guide `../apple-signing-setup.md`, and the legal drafts in
`ISPApp-TunnelHub/docs/legal/` (`compliance-gaps.md` is the product-change
list this file builds on).

## 0. Already done

- [x] Wantastic LLC enrolled as an **organization** (5.4 requirement).
      Team ID `7R6PNABZ7H` (`apple-signing-setup.md` §4b).
- [x] Packet tunnel as an **app extension** (`packet-tunnel-provider`, not
      the system-extension variant), no self-update, no launchd
      (`apple/CONTRACT.md`). Go core embedded with **no subprocesses**,
      sign-in included: since `75baa36` embedded builds take the device ID
      from a random ID kept in the App Group container instead of
      `machineid` (which ran `ioreg`): `init() { auth.UseStateDirIdentity(true) }`
      in `internal/embedcore/api.go`, `stateDirDeviceID` in
      `internal/auth/deviceid.go`. `TestEmbeddedRunsNoCommands` now runs
      `claim.wait` and `config.from_claim` under its no-fork check.
- [x] **5.4 data declaration screen** built (`75baa36`):
      `apple/Sources/WantasticTray/DataDeclaration.swift`, the launch gate in
      `apple/App/AppDelegate.swift`, About → "Your data and Wantastic…", all
      five languages. Spec and the remaining gaps: `vpn-consent-screen.md`.
- [x] `ITSAppUsesNonExemptEncryption` = YES in the app's `Info.plist`
      (`apple/project.yml`, `apple/App/Info.plist`).
- [x] `PrivacyInfo.xcprivacy` bundled in **both** targets: `apple/project.yml`
      lists `../docs/app-store/PrivacyInfo.xcprivacy` as a resource of the app
      and of the extension.
- [x] Legal drafts written (privacy policy, terms, 5.4 declaration, label,
      gaps). Not yet reviewed by a lawyer.

## 1. Open decisions

**The single list of what still needs the owner.** Other files in this pack
point here instead of repeating the options. Where a recommendation is
given it is only that.

Decided and built (Dec 2026, the owner chose the compliant option
everywhere): the Mac app runs no speed test and does not read the LAN
neighbour table; only names in the account's private network go to the hub
(`dns_match_domains`, the public fallback resolver dropped); the hub's
ipwho.is fallback and RDAP/registry lookups are removed (local database
only, blank on a miss, no ISP/ASN); the DNS match domains are not search
domains (`matchDomainsNoSearch`) and there is no `[""]` catch-all; the Mac
app sends no processor name, memory, uptime, NTP servers or interface
traffic counters, and no speed-test telemetry (an old `network-speed.json`
is deleted at start); the native console (Wantastic window) has no link to
the web billing or sign-up page and no App Store subscription text; WUSP
Upload/Download stay inside the App Group container; NAT64 synthesis for the
hub's IPv4 literal on IPv6-only networks; About → Privacy Policy, Terms of
Service and Delete account…; the declaration text uses guideline 5.4's
wording and has no Ask AI sentence (`DataDeclaration.currentVersion` 2).

**Publication and pages.**

- [ ] **[OWNER] Publish the privacy policy, terms and support pages.** Today
      `/privacy` and `/terms` on the console are short placeholders
      (`PublicPage.svelte`) and `/support` does not exist (`listing.md`). The
      app's About menu and the consent screen link to
      `https://console.wantastic.app/privacy` and `/terms`. Also choose one
      host (`console.wantastic.app` or `wantastic.app`) and use it everywhere.
- [ ] **[OWNER/lawyer] Privacy policy wording.** §1 says "for any purpose
      other than providing…"; guideline 5.4 asks the policy to commit that the
      app does not "sell, use, or disclose to third parties any data for any
      purpose" (the consent screen now uses that sentence). Align §1, add the
      split DNS to §4, and decide the DB-IP attribution (the "IP to City Lite"
      database is CC BY 4.0, which asks for credit where its data is shown).
      The lawyer's declaration draft (`ISPApp-TunnelHub/docs/legal/vpn-data-declaration.md`)
      still has "for any other purpose" and the Ask AI sentence; bring it in
      line with the built screen (`vpn-consent-screen.md`, version 2).
- [ ] **[OWNER/lawyer] DNS with an exit node.** While an exit node is in
      use the tunnel is the default route, Apple ignores `matchDomains`, and
      every DNS query goes to the hub, which forwards non-tenant names to
      Cloudflare's public resolver 1.1.1.1 (hub `tenant_dns.go`). The consent
      text now says all DNS goes to our server with an exit node; decide
      whether the policy §4/§9 and the consent must also name Cloudflare as
      the upstream resolver, or whether the hub should resolve exit-node DNS
      without a third party.
- [ ] **[OWNER] Links from the app to the full web console.** The app opens
      the web console (tray "Open console", "Log in in browser…", the
      window's "Open in browser" for Topology/Exit nodes/Local access/Access
      control, "Edit in browser" on Account). The web console itself has a
      Billing page and a sign-up page with paid plans and Stripe checkout.
      The app never links to those pages directly (no `WebPage.billing` or
      `.register`), but a reviewer can reach them in the browser. Accept
      (common for multiplatform services, 3.1.3(b)), or hide Billing/upgrade
      in the web console for sessions started from the app (hub change).

**Account and data.**

- [ ] **[OWNER] Phone number at sign-up.** Required today (`compliance-gaps.md`
      #2). Make it optional, or write down the anti-abuse reason for 5.1.1(v);
      the demo account must have its phone verified already.
- [ ] **[OWNER/lawyer] Phone number, payment info, purchase history** in the
      privacy label (`privacy-label.md` §2).
- [ ] **[OWNER] Re-showing the declaration after a text change**
      (`vpn-consent-screen.md` rule 8). The text changed, so
      `DataDeclaration.currentVersion` is now 2: Macs that accepted version 1
      see the new text on the next app launch, but until then the System
      Settings VPN switch can still start the tunnel. (a) Accept the gap
      (nothing has shipped through the store, so it only touches test
      installs), or (b) move the flag to the App Group suite (`1C8F.1`
      instead of `CA92.1`) and make `startTunnel` refuse while it is behind.
      If you would rather not re-show the text on test Macs, set
      `currentVersion` back to 1 (one line).
- [ ] **[OWNER] Split DNS on Android.** The Mac mapper's `[""]` fallback is
      dropped (no catch-all; `matchDomainsNoSearch = true`). Android's
      embedded core is unchanged (all DNS to the hub, then 1.1.1.1): decide
      whether the Play build gets the same split.
- [ ] **[OWNER] Interface MAC addresses.** The Mac app still sends each
      interface's MAC address (declared in the consent text and label as
      Device ID). Keep (the hub can match this Mac to the LAN hosts its
      routers see) or omit in embedded mode for data minimisation.

**Store and business.**

- [ ] **[OWNER] Guideline 3.1.3: how the app relates to paid plans.** Plans
      are sold on the website (Stripe); the app has no in-app purchase and no
      purchase link. 3.1.3(f) (free stand-alone companion) lists only VoIP,
      cloud storage, email and web hosting, so it does not name a VPN; the
      stronger argument is that the app unlocks nothing in-app, plan limits
      are enforced on the server, free accounts work fully, and the app has
      no call to action to buy (3.1.1(a) and 3.1.3 allow outside-purchase
      links only in the US storefront; keep any "upgrade" wording out of the
      app elsewhere). The native console's Billing page is read-only (plan,
      status, renewal/trial dates), has no "Open in browser", and the window
      has no "Create an account" link (the web sign-up page has the plan
      picker and checkout); `billingNeverLinksToAPurchasePage` guards it. Remaining risk: if paid plans unlock features used in
      the app, 3.1.1/3.1.3(b) may ask for in-app purchase. Fill the sentence
      in `review-notes.md` ("Account and purchases") to match.
- [ ] **[OWNER] Territories.** Exclude at least **China mainland** (VPN apps
      need a government licence there; 5.4 requires licence details in the
      review notes for any such territory you keep). Ask the lawyer about
      others where VPN providers must license or log (for example India's
      2022 CERT-In logging directive conflicts with "never logged").
      **France**: either file the ANSSI declaration for a "secure
      communications" product and upload it, or exclude France until it is
      filed (`compliance-gaps.md` #7).
- [ ] **[OWNER/export counsel] Export classification** (section 6):
      mass-market treatment (5D992.c, EAR §740.17(b)(1)) or a CCATS, and
      whether any BIS report is still owed (see the [VERIFY] in section 6).
- [ ] **[OWNER] Copyright line** "2026 Wantastic LLC" vs `LICENSE`
      "Copyright (c) 2026 ISPApp" (`listing.md`).
- [ ] **[OWNER] Version number** for the store: `apple/project.yml` sets
      `MARKETING_VERSION` 1.0.0. Confirm, or follow the wantasticd version
      (`1.0.10x`). `CFBundleShortVersionString` must only go up afterwards.
- [ ] **[OWNER] Secondary category**: Developer Tools, Productivity, or none
      (`listing.md`).
- [ ] **[OWNER/lawyer] "WireGuard" in the description** with the trademark
      notice, pending a check of the WireGuard trademark policy
      (`listing.md`, [TO CONFIRM]).
- [ ] **[OWNER] Store age rating**: 4+ from the questionnaire while the
      terms set an 18+ service age; keep 4+, or look for a way to raise it
      (`listing.md`).
- [ ] **[OWNER] Release option**: "Manually release this version"
      (recommended for a first VPN release) or automatic (section 5).
- [ ] **[OWNER] Demo account relay limit**: raise it on the demo account, or
      accept slow LAN pages in review if that path is relayed. It does not
      affect the exit-node test, which never relays (`review-notes.md`,
      "Before submitting" item 4).

## 2. Product blockers (must be in the submitted build)

From `compliance-gaps.md`, with what this pack found added.

- [x] **[ENG] 5.4 data declaration screen** (`vpn-consent-screen.md`):
      before any configuration, sign-in or network request; reachable from
      About. (gap #5) Built in `DataDeclaration.swift` (`75baa36`).
- [x] **[ENG]** Declaration text updated in all five languages
      (`Catalog.swift` `consent.*`, `vpn-consent-screen.md`): guideline 5.4's
      sentence, the split DNS and the exit-node exception, the Mac's
      model/time zone/interfaces with their IP and MAC addresses (exactly what
      the extension sends), no Ask AI paragraph;
      `DataDeclaration.currentVersion` 2 (not raised again: version 2 has not
      shipped).
- [x] **[ENG] Native console disclosed** (`review-notes.md`, `listing.md`,
      `privacy-label.md` D16 to D19): in-app email/password/2FA sign-in,
      Overview, Devices, Account with Delete account, read-only Billing.
      4.8: the window signs in only with Wantastic's own accounts (no
      third-party or social login in the app), so Sign in with Apple is not
      required; re-check if the browser sign-in ("Log in in browser…") ever
      offers Google or another identity provider, since the app starts that
      flow [OWNER: confirm which Auth0 connections are enabled].
      5.1.1(v): the app offers no account creation; deletion is in the app
      (About → Delete account…, Account → Delete account…).
- [x] **[ENG] Account deletion.** About → "Delete account…" opens the native
      console's Account page (Delete account) when the console is signed in,
      otherwise the web console's Accounts → Profile page. Server-side
      erasure exists (hub `47cefb12`, branch `wantastic.app`; **not deployed**
      as far as this pack can tell: deploy hub and portal before submitting).
      (gap #1)
- [ ] **[ENG] Phone number** optional or justified at sign-up (section 1).
      (gap #2)
- [ ] **[ENG] Ask AI consent** in the console. (gap #3; the Mac app has no
      Ask AI and its consent screen no longer mentions it, but the policy
      promises the consent step.)
- [x] **[ENG] Policy and terms links in the app**: About → "Privacy Policy"
      and "Terms of Service". (gap #10)
- [ ] **[ENG] Publish the full privacy policy and terms** at the chosen URLs;
      today `/privacy` and `/terms` on the console show short placeholders
      (`PublicPage.svelte`).
- [ ] **[ENG] Support page** at `https://console.wantastic.app/support` with
      contact details (does not exist).
- [ ] **[ENG] Retention job on** in production and periods set. (gap #8)
- [ ] **[ENG] Acknowledgements.** Third-party licences shipped in the binary
      (gVisor and gRPC are Apache-2.0, which requires the notices; the MIT
      and BSD ones need their copyright lines). Add an "Acknowledgements"
      item under About or a file in the bundle.
- [x] **[ENG] Speed test, neighbour table, DNS, ipwho.is (hub)**
      implemented as decided; `privacy-label.md`, `PrivacyInfo.xcprivacy`
      (no Performance Data) and `review-notes.md` updated. Also built: no
      uptime/CPU/memory/counters from the extension, stale speed-test cache
      deleted, hub RDAP removed. Left: the consent re-show (section 1), and
      re-running the symbol audit on the next archive.
- [x] **[ENG] Transfers stay in the container (2.5.2).** In the app
      extension every WUSP Upload/Download path must resolve inside the App
      Group state directory; others are refused before anything is read,
      written or fetched (`internal/agent/usp.go` `checkTransferPath`,
      `TestEmbeddedTransfersStayInContainer`).
- [x] **[ENG] Dormant code left out of the App Store core.** The ONU SDK's
      `/dev/mem` C code is built on Linux only (no `xpon_*` symbols on
      macOS/iOS), and `make apple-core` / `ios-core` build with
      `-tags embedcore_apple`, which drops the macOS account tools
      (`osusers_darwin.go`). The self-update and modem packages are still
      linked (inert in the extension: no self-update when embedded, no modem
      on a Mac); tagging them out needs stubs across `internal/agent` and
      `internal/wusp/platforms` and was left as too risky for this pass.

## 3. Certificates, identifiers, profiles

All in `../apple-signing-setup.md` §3, §4 and §4b; not repeated here.

- [ ] **[OWNER]** Apple Distribution and **Mac Installer Distribution**
      certificates in this Mac's keychain, with private keys.
- [ ] **[OWNER]** App IDs `app.wantastic.mac` and `app.wantastic.mac.tunnel`
      with **Network Extensions** and **App Groups**; App Group
      `group.app.wantastic.mac`; the two **Mac App Store Connect** profiles.
- [ ] **[VERIFY]** App Group identifier form on macOS. `group.`-prefixed
      groups on macOS need the group registered and present in the
      provisioning profile; the older macOS form is team-ID-prefixed
      (`7R6PNABZ7H.…`). `CONTRACT.md` calls the current ID a placeholder.
      Check in the first TestFlight build that
      `containerURL(forSecurityApplicationGroupIdentifier:)` returns a URL
      in **both** the app and the extension (the provider fails with
      `noAppGroup` otherwise) and that macOS shows no "access data from
      other apps" prompt.
- [ ] **[VERIFY]** The Network Extensions capability with
      `packet-tunnel-provider` needs no separate request from Apple for
      App Store distribution. As far as I know it is available to every
      paid team; confirm when ticking the capability.

## 4. Xcode project (`apple/`)

Not edited by this pack. The source is `apple/project.yml` (XcodeGen),
re-read at `75baa36`; re-check after later changes.

- [x] Both targets: `com.apple.security.app-sandbox`,
      `com.apple.security.application-groups` (`group.app.wantastic.mac`),
      Network Extension `packet-tunnel-provider`; app `network.client`;
      extension `network.client` + `network.server`. Manual signing with
      "Apple Distribution" and the "Wantastic (Tunnel) Mac App Store"
      profiles for Release. `ENABLE_HARDENED_RUNTIME: YES` (needed for
      notarization, not for the Mac App Store; harmless here).
- [x] App `Info.plist`: `LSUIElement` true, `LSApplicationCategoryType`
      `public.app-category.utilities`, `NSHumanReadableCopyright`
      "© 2026 Wantastic LLC", `MARKETING_VERSION` 1.0.0,
      `CURRENT_PROJECT_VERSION` 1.
- [x] Extension `Info.plist`: `NSExtensionPointIdentifier`
      `com.apple.networkextension.packet-tunnel`, principal class
      `$(PRODUCT_MODULE_NAME).PacketTunnel`.
- [x] App `Info.plist`: `ITSAppUsesNonExemptEncryption` = YES (section 6).
- [x] Both bundles link `libwantastic.a` (the app runs `claim.wait` /
      `config.from_claim` at sign-in), so the privacy manifest applies to
      both; no subprocess in either (section 0).
- [x] `docs/app-store/PrivacyInfo.xcprivacy` is a resource of **both**
      targets in `apple/project.yml`.
- [ ] **[ENG]** After the first archive, open Xcode's privacy report
      (Organizer → the archive → Generate Privacy Report) and compare it
      with `privacy-label.md`.
- [ ] **[VERIFY] Local network privacy** (macOS 15 and later, Apple TN3179).
      The core talks to the LAN: PCP/NAT-PMP to the gateway, UPnP SSDP
      multicast, LAN P2P candidates, local-access forwarding. I could not
      confirm whether a packet tunnel **app extension** is subject to the
      local network prompt. Add `NSLocalNetworkUsageDescription` to the app
      and extension `Info.plist` anyway, then test on macOS 15+ that LAN P2P,
      port mapping and local access work and see which process (if any)
      prompts. On macOS I believe the multicast entitlement
      (`com.apple.developer.networking.multicast`) is not needed (it is an
      iOS entitlement); confirm.
- [ ] **[ENG]** Login at startup, if wanted: only through
      `SMAppService.mainApp` after the user turns it on (2.4.5(iii)); never
      register silently.
- [ ] **[ENG]** `make apple-core` (arm64 + amd64, macOS 14 minimum) before
      every archive; `lipo -info apple/core/libwantastic.a` shows both
      architectures.

## 5. App Store Connect app record

- [ ] **[OWNER]** My Apps → **+** → New App: platform **macOS**, name, primary
      language English (U.S.), bundle ID `app.wantastic.mac`, SKU
      `wantastic-mac`, user access Full. Needs Account Holder, Admin or App
      Manager. (`listing.md` has every value.)
- [ ] **[OWNER]** Check the **seller name** shows "Wantastic LLC" and the
      legal entity address matches the terms.
- [ ] **[OWNER]** Agreements: the Free Apps agreement comes with the program
      membership. The **Paid Apps** agreement, tax and banking forms are
      needed only if the app gets a price or in-app purchases (not in 1.0).
- [ ] App Information: subtitle, categories, content rights, age rating
      questionnaire, copyright, privacy policy URL, optional EULA
      (`listing.md`).
- [ ] **[OWNER]** **App Privacy**: enter `privacy-label.md` §2 after section 1
      is decided. Publishing the answers is separate from saving them; press
      **Publish**.
- [ ] Pricing and Availability: **Free**; territories per section 1.
- [ ] Version page: promotional text, description, keywords, support URL,
      marketing URL, screenshots (`screenshots.md`), App Review Information
      (`review-notes.md`), release option per section 1 (**Manually release
      this version** recommended for a first VPN release).

## 6. Export compliance (encryption)

Apple's rules were read on 1 Dec 2026 for `compliance-gaps.md` #7; that
section is the reference. What applies here:

- What the app contains: **WireGuard** in the Go core (ChaCha20-Poly1305,
  Curve25519, BLAKE2s, from `golang.org/x/crypto`), Go's own **TLS** for the
  TCP/TLS fallback and HTTPS to Wantastic, and Apple's **CryptoKit**
  (X25519 + an AEAD in `SessionCipher`) for the console channel in
  `WantasticKit`. All standard, published algorithms; the WireGuard and Go
  TLS ones are **not** Apple's OS encryption. The app's main purpose is
  secure communication.
- [x] **[ENG]** `ITSAppUsesNonExemptEncryption` = **YES** in the app's
      `Info.plist` (with NO, uploads skip the questions and the claim would
      be wrong). Done in `apple/project.yml`.
- [ ] **[OWNER]** In App Store Connect, answer the encryption questions as
      "standard encryption algorithms instead of, or in addition to, using
      or accessing the encryption within Apple's operating system". Apple
      then asks about availability in France and about documentation.
      [VERIFY the exact current sequence of questions on the day; I do not
      have it word for word.]
- [ ] **[OWNER]** With export counsel (open decision, section 1):
      mass-market treatment (5D992.c, EAR §740.17(b)(1)) or a CCATS; keep a
      written record. **Annual self-classification report to BIS:**
      [VERIFY with export counsel: likely not required for a mass-market end
      item since BIS's March 2021 encryption rule, which kept it mainly for
      components, chipsets, libraries and toolkits; Apple's page still
      mentions it generically.] `compliance-gaps.md` #7 (hub repo, not edited
      here) carries the older "annual self-classification report" line and
      should get the same [VERIFY]. France: ANSSI declaration or exclude
      France.
- [ ] If Apple returns a compliance code, add `ITSEncryptionExportComplianceCode`
      to `Info.plist` so later builds skip the questions.

## 7. Build and upload

Needs Xcode and the generated project (`cd apple && xcodegen generate`,
see `apple/RUNNING.md`), on the Mac that holds the distribution keys.

- [ ] **[ENG]** Product → Archive (scheme for the app, Release, "Any Mac").
- [ ] **[ENG]** Organizer → **Validate App** first. Fix every error
      (entitlements, profiles, Info.plist keys, privacy manifest) before
      uploading.
- [ ] **[ENG]** Organizer → Distribute App → **App Store Connect** → Upload.
      Xcode signs the app and the extension with **Apple Distribution** and
      wraps them in a `.pkg` signed with **Mac Installer Distribution**.
      Command-line alternative: `xcodebuild -exportArchive` with
      `method = app-store-connect`, then upload the `.pkg` with Transporter
      or `xcrun altool --upload-app` [VERIFY altool upload is still
      supported on the day; Apple retired it for notarization, not for
      uploads, as far as I know].
- [ ] Raise `CFBundleVersion` for every upload; App Store Connect rejects a
      repeated build number for the same version.
- [ ] Wait for the build to finish processing (email); answer export
      compliance if `Info.plist` did not settle it.

## 8. TestFlight for Mac

- [ ] **[OWNER]** Add **internal testers** (App Store Connect users with a
      role; up to 100). Internal builds need no Beta App Review.
- [ ] Testers install the **TestFlight app for Mac** and accept the invite.
      Builds expire after 90 days.
- [ ] External testers (optional, up to 10,000): need Test Information
      (beta description, feedback email, privacy policy URL) and a **Beta
      App Review** of the first build.
- [ ] Test plan on at least one Apple silicon and one Intel Mac, on a
      Mac that never ran Wantastic:
  - [ ] the consent screen appears first and the menu-bar item only after
        Continue; nothing touches the network before Continue (watch with
        Little Snitch or `nettop`); About → "Your data and Wantastic…"
        reopens it with Close;
  - [ ] VPN configuration prompt, sign-in (QR and browser), connect,
        disconnect, quit;
  - [ ] exit node use and back (needs a direct P2P path: exit traffic is
        never relayed, so test it also on a network that blocks UDP and
        check the menu explains why it is unavailable); exit node offer;
        local access both ways; ping; two accounts and switching;
  - [ ] Wi-Fi ↔ Ethernet switch, sleep and wake, reboot with the VPN on;
  - [ ] **IPv6-only network (NAT64), guideline 2.5.5**: "Apps must be
        fully functional on IPv6-only networks" applies to all apps, Mac
        included. **[ENG, built]** The hub endpoint is an IPv4 literal; with
        no IPv4 route the embedded core discovers the network's NAT64 prefix
        (RFC 7050, `ipv4only.arpa`) and dials the hub at the synthesized
        IPv6 address (RFC 6052), also after a move between networks
        (`internal/device/nat64.go`; unit-tested with a fake resolver, not
        yet on a real NAT64 network). Test it as `apple/RUNNING.md`
        "IPv6-only (NAT64) test" describes, otherwise the review can fail at
        "could not connect";
  - [ ] App Group container used by both processes; no permission prompts
        other than the VPN one (and the local network one if section 4
        shows it);
  - [ ] update from one TestFlight build to the next keeps the account and
        the VPN configuration.

## 9. Submit

- [ ] **[OWNER]** Demo account and test devices live (`review-notes.md`,
      "Before submitting"), checked the day before.
- [ ] Screenshots captured from the TestFlight build (`screenshots.md`).
- [ ] Select the build on the version page; check every field once more.
- [ ] **[OWNER]** **Add for Review → Submit**. Watch App Store Connect and the
      contact email; answer reviewer questions within a day.
- [ ] After approval: **[OWNER]** release manually; check the live page,
      the privacy label and the age rating; install from the store on a
      clean Mac.

## Things I am not sure about (check before relying on them)

- Whether a BIS self-classification report is still owed for this app
  (section 6).

- The exact current age-rating questions (revised in 2025) and whether the
  store rating can be raised above the questionnaire result.
- The exact current export-compliance question sequence in App Store
  Connect.
- Whether macOS local network privacy applies to a packet tunnel app
  extension, and whether `group.`-prefixed App Groups work unchanged in a
  Mac App Store build.
- Mac app preview video size (1920 × 1080 as I recall).
- The current wording of the 2025 US-storefront change to 3.1.1/3.1.3.
- Whether `xcrun altool --upload-app` is still a supported upload path.
- Whether Apple treats data collected only on the website, but linked to
  the app's account, as collected "by the app" for the label.
