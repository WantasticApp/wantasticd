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

Every owner decision this pack needs, in one place. Nothing here has been
decided; where a recommendation is given it is only that. Several change the
product, the label and the texts, so settle them before the rest. Other
files point here instead of repeating the options.

**What the Mac app (or the hub) sends to third parties.** Each one must be
turned off, or disclosed in the policy, the label, the consent screen and
the review notes (`review-notes.md` has a slot for each).

- [ ] **[OWNER] Speed test in the Mac app.** The core runs a daily automatic
      speedtest.net test inside the extension (`privacy-label.md` mismatch 1).
      Turn it off in embedded mode (recommended), or disclose Ookla as a
      recipient in the policy, label and consent screen.
- [ ] **[OWNER] LAN neighbour table on the Mac.** On by default; sends other
      devices' IP and MAC addresses (mismatch 2). Off in embedded mode, or
      disclose.
- [ ] **[OWNER] DNS path.** While connected, every DNS query goes to the hub
      and on to Cloudflare 1.1.1.1 (mismatch 5). Disclose, or send only
      tenant names to the hub (`dns_match_domains`), or resolve upstream
      without a third party.
- [ ] **[OWNER] ipwho.is fallback on the hub** (mismatch 12). When the local
      MaxMind lookup misses, the hub sends device public IPs to
      `https://ipwho.is/` for a location estimate, which contradicts the
      policy's "No data is sent" (§5.3). Remove the HTTP fallback (MMDB only,
      blank country on a miss; recommended, a hub change), or disclose
      ipwho.is in the policy §5.3 and §9, the label and the consent screen.
- [ ] **[OWNER] System uptime to the hub** (`Device.DeviceInfo.UpTime` from
      `kern.boottime`): omit in embedded mode (recommended,
      `PrivacyInfo.xcprivacy` note) or keep and accept the risk.

**Consent screen.**

- [ ] **[OWNER] Re-showing the declaration after a text change**
      (`vpn-consent-screen.md` rule 8, known gap). Acceptance lives in the
      app's `UserDefaults.standard`; after a raise of
      `DataDeclaration.currentVersion` the System Settings VPN switch can
      start the extension before the app shows the new text. (a) Accept the
      gap (it only matters after the first raise), or (b) move the flag to the
      App Group suite (`1C8F.1` instead of `CA92.1` in the manifest) and make
      `startTunnel` refuse while the accepted version is behind.
- [ ] **[OWNER/lawyer] Ask AI sentence** on the Mac consent screen ("Ask AI
      is optional…"): keep it (the built screen does; the legal draft prefers
      it) or drop it from the Mac version (`vpn-consent-screen.md`).

**Store and business.**

- [ ] **[OWNER] Guideline 3.1.3: how the app relates to paid plans.** Plans
      are sold on the website (Stripe); the app has no in-app purchase.
      Options:
      a) **3.1.3(f) free stand-alone companion** to a paid web service: no
         purchasing in the app and no call to action to buy outside it. The
         listing (`listing.md`) and the tray already say nothing about
         plans. Risk: the tray's "Open console" leads to a site with billing
         pages; reviewers have accepted this pattern for other companion
         apps but it is their call.
      b) Add Apple in-app purchase for the plans (large work; changes the
         policy §5.2, terms, label rows for purchases).
      c) In the **US storefront only**, Apple's guidelines were changed in
         2025 to allow buttons and links to outside purchases. [VERIFY the
         current wording of 3.1.1(a)/3.1.3 before relying on it.]
      Recommended: (a) for 1.0. Fill the sentence in `review-notes.md`
      ("Account and purchases") to match.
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
- [ ] **[OWNER] Privacy policy host.** `console.wantastic.app/privacy` (this
      pack and the built consent screen) or `wantastic.app/privacy` (legal
      drafts). One URL everywhere.
- [ ] **[OWNER] Copyright line** "2026 Wantastic LLC" vs `LICENSE`
      "Copyright (c) 2026 ISPApp" (`listing.md`).
- [ ] **[OWNER/lawyer] Phone number, payment info, purchase history** in the
      privacy label (`privacy-label.md` §2).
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
- [ ] **[ENG]** Update the declaration text (all five languages,
      `Catalog.swift` `consent.*`) for whichever flows section 1 keeps, and
      raise `DataDeclaration.currentVersion` if it is changed after a build
      has shipped.
- [ ] **[ENG] Account deletion.** Guideline 5.1.1(v) requires in-app
      deletion for apps that **support account creation**. The Mac app
      creates no account (sign-up is on the web), so the rule may not bind it
      strictly, but the legal drafts promise in-app deletion and reviewers
      often ask. Minimum: a "Delete account…" item that opens the console's
      deletion page, plus real server-side erasure. (gap #1)
- [ ] **[ENG] Phone number** optional or justified at sign-up. (gap #2)
- [ ] **[ENG] Ask AI consent** in the console. (gap #3; console, but the
      policy and the consent screen promise it.)
- [ ] **[ENG] Policy and terms links in the app**: About submenu items for
      "Privacy Policy" and "Terms of Service". (gap #10)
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
- [ ] **[ENG] Implement whatever section 1 decided** for the speed test,
      neighbour table, DNS, ipwho.is (hub), uptime and the consent re-show,
      then re-run the symbol audit and update `privacy-label.md`,
      `PrivacyInfo.xcprivacy` and the slots in `review-notes.md`. (Device ID:
      done in `75baa36`, no decision left.)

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
        included. **[ENG]** The hub endpoint is an IPv4 literal
        (`tunnel_remote_address` in `embed-core-contract.md` §8), and Go
        dials a literal without NAT64 synthesis; nothing in the core
        synthesizes `64:ff9b::/96` or an RFC 7050 (`ipv4only.arpa`) prefix
        today (only its fallback DNS list alternates IPv4 and IPv6). Either
        give the hub endpoint a hostname with an AAAA path, or synthesize the
        NAT64 address before dialing, then test: macOS Internet Sharing has a
        "Create NAT64 Network" option (hold Option when opening Sharing;
        [VERIFY] on the current macOS). Otherwise the review can fail at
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
