# App Privacy answers: Wantastic for macOS (from the code)

The answers for App Store Connect → **App Privacy**, derived from what the
shipped code sends, then compared with the lawyer draft
`ISPApp-TunnelHub/docs/legal/app-privacy-label.md`. Every mismatch is listed
in "Mismatches with the legal draft" with the code that shows it.

Read on 3 Dec 2026, wantasticd `main` at `3955449`, hub `wantastic.app` at
`84679569`; re-checked against wantasticd `75baa36` (embedded device ID, Xcode
project, data declaration screen) and the hub's geolocation code. What was
read:

- Mac app: `apple/Sources/**` (tray, control, tunnel provider, `WantasticKit`).
- Go core as embedded in the extension: `internal/embedcore`,
  `internal/agent` (`agent.go`, `usp.go`, `network_speed.go`,
  `api_accounts.go`), `internal/auth` (`deviceid.go`, `persistence.go`,
  `claim*.go`), `internal/wusp/platforms` (`host.go`, `desktop.go`,
  `desktop_darwin.go`, `embedded.go`, `osneighbors*.go`, `osusers_backend.go`,
  `osfeatures.go`), `internal/linkdiscovery`, `internal/diaglog`, `go.mod`.
- Hub: `internal/server/tenant_dns.go` (the DNS the Mac is pointed at),
  `internal/grpc/topology_advanced.go` (public-IP geolocation), console
  `/privacy` and `/terms` routes.
- A symbol audit of the core built as the extension links it
  (`-buildmode=c-archive`, darwin/arm64): no crash, analytics or advertising
  library; see `PrivacyInfo.xcprivacy` for the required-reason symbols.

**Scope answer for the legal draft's open question:** the macOS app **embeds
a native console** for part of the console: the Wantastic window (More →
Open Wantastic…, `apple/Sources/WantasticConsole/`,
`apple/Sources/WantasticConsoleAPI/`, `apple/App/ConsoleWindowController.swift`).
It has its own sign-in (email, password and, when the account has two-step
sign-in, a TOTP/SMS/email code, typed in the app and sent to the hub over the
encrypted console channel) and these pages: Overview, Devices (rename,
remove, notes, ping), Account (plan, sign out, Delete account) and Billing
(plan, status, renewal or trial end; read-only, no purchase, no link to
buy). Topology, Exit nodes, Local access and Access control open the web
console in the browser. Ask AI, maps, payments, configuration backups and
router telemetry views are **not** in the app. What the window adds to the
label is in rows D16 to D19. Several items the draft marks "(console-only)"
are also collected by the Mac app itself, because the Go core runs its WUSP
collectors on the Mac; see mismatches 1 and 2.

## 1. What the Mac app sends, item by item

"Hub" is the Wantastic server; WUSP is the management channel inside the
tunnel. All of it is stored against the account unless said otherwise.

| # | Data | Code | Goes to | Apple type |
|---|---|---|---|---|
| D1 | WireGuard public key (never the private key) | `claim.wait`, `config.from_claim` (`internal/embedcore/ops_core.go`) | console / hub | Identifiers → Device ID |
| D2 | **Hashed install ID**: HMAC-SHA256 of a random 128-bit ID created on first use and kept in `.device-id` in the App Group container. No hardware identifier and no subprocess; the app and the extension share it | `auth.HashedDeviceID` / `auth.ProtectedDeviceID` in state-directory mode (`internal/auth/deviceid.go`, `stateDirDeviceID`), switched on for every embedded build by `init() { auth.UseStateDirIdentity(true) }` in `internal/embedcore/api.go`. Used by `claim.wait` (run by the **app** at sign-in), `config.from_claim` and account claims in the extension. `TestEmbeddedRunsNoCommands` runs `claim.wait` and `config.from_claim` under its no-subprocess check | console | Identifiers → Device ID |
| D3 | Random device serial `WANTASTIC-…` and device ID from the claim | `auth.PersistentSerialNumber` (`persistence.go`), `usp.go` | hub (WUSP) | Identifiers → Device ID |
| D4 | Account ID / tenant of the device | the claim config | hub | Identifiers → User ID |
| D5 | Hostname (also in the sign-in QR/link as the suggested device name) | `os.Hostname` in `desktop_darwin.go`; `auth.BuildClaimURL` | hub, console | Other Data |
| D6 | Mac model id, macOS version and build, CPU architecture. **Not** the processor name, RAM total or free (left out in the extension) | `desktop_darwin.go` (`sysctl` only, in-process; `inProcess` skips `machdep.cpu.brand_string`, `hw.memsize`, free pages) | hub (WUSP `Device.DeviceInfo.*`) | Other Diagnostic Data |
| D7 | ~~System uptime~~ **Not sent from the Mac app**: `kern.boottime` is not read in the extension, so no `Device.DeviceInfo.UpTime` | `desktop_darwin.go` (`if !p.inProcess`); `TestEmbeddedBackendRunsNoCommands`, `TestEmbeddedDesktopProbe` | — | Not collected |
| D8 | Time zone and current local time | `/etc/localtime`, `desktop.go:151-152` | hub | Other Data |
| D9 | **Every network interface**: name, up/down, MTU, type, **IPv4/IPv6 addresses**, and the **MAC address** of each interface. **No** byte/packet counters (not read in the extension) and no NTP servers | `appendDesktopInterfaceFields` (`desktop.go`); counters skipped by `inProcess` in `desktop_darwin.go` | hub | Device ID (MACs) and Other Data |
| D10 | ~~LAN neighbours~~ **Not read in the Mac app.** The ARP/NDP table is not read inside the app extension; the model reports `Installed=false` | `collectNeighbors` (`osneighbors.go`, `!b.embedded`); `TestEmbeddedBackendRunsNoCommands` checks no neighbour row is sent | — | Not collected |
| D11 | ~~Daily internet speed test~~ **Not run in the Mac app.** The speedtest.net (Ookla) measurement is not started in embedded mode | `agent.go` (`speedTest := a.usp != nil && !device.Embedded()`) | — | Not collected |
| D12 | Public IP and port, handshake and connection times, traffic counters, relay rate, NAT class and per-peer path (direct/relay/TCP) | WireGuard + P2P Phase 2 (`internal/device/wireguard-go/device/p2p_*.go`) | hub (and the hub's STUN observers, which are Wantastic's). The hub estimates country/city from the public IP with a **local** DB-IP database only; the ipwho.is fallback and the RDAP/registry lookups are removed, so the IP goes to no third party and no ISP/ASN is derived (mismatch 12; hub `topology_advanced.go`, `TestPublicIPLocationIsLocalOnly`) | Other Diagnostic Data (+ Coarse Location derived on the hub) |
| D13 | **DNS queries for names in the account's private network only** (`*.wantastic.internal` and the reverse zones of the tenant prefixes). The core reports `dns_match_domains` and keeps only the tenant resolver (the public fallback 1.1.1.1 is dropped), so every other query stays on the Mac's own resolver and never reaches Wantastic or Cloudflare. The match domains are not search domains (`matchDomainsNoSearch = true`), so a single-word lookup is never completed with them and sent to the hub. **Exception: exit node.** While an exit node is in use the tunnel is the default route, Apple ignores `matchDomains`, and **all** DNS queries go to the hub's tenant resolver, which answers private names and forwards the rest to its upstream resolver (Cloudflare 1.1.1.1, from the hub's own address; hub `tenant_dns.go`, `tenantDNSUpstream`). The consent text says so. Not logged per query and not stored | `splitTenantDNS` (`internal/device/embedded_dns.go`), `NetworkSettingsMapper.swift` | hub (in memory); without an exit node the hub never forwards these names upstream (`shouldResolveUpstream`) | Not collected |
| D14 | The Mac's public IP, fetched by the tray for the "IP:" row | `TrayRows.swift:155` → `https://get.wantastic.app/cdn-cgi/trace` | Cloudflare edge of Wantastic's own domain | Not collected (not stored) |
| D15 | Core log file `wantastic-core.log` | `embedcore/engine.go:319` | **Stays on the Mac** (App Group container). No upload path found | Not collected |
| D16 | **Wantastic window sign-in**: email, password, two-step code (when the account has one), "keep me signed in" | `SignInModel.swift`, `WantasticConsoleAPI/Login.swift` over the console channel (`ConsoleConnection.swift`, X25519 + AEAD) | hub (checked, not stored by the app; the password is never written to disk) | Contact Info → Email Address (already Collected); credentials are authentication, App Functionality |
| D17 | **Console session token** | `SessionStore.swift`: Keychain (data protection keychain in the signed app) | stays on the Mac; sent to the hub to authenticate | Identifiers → User ID (already Collected) |
| D18 | **Response cache** of what the window shows (account name/email/plan, device list, device details and notes, subscription status) for offline display | `ResponseCache.swift`, `console-cache` in the App Group container; cleared on sign-out and account deletion | **Stays on the Mac** | Not an extra collection: the same data the hub already holds (rows above, Name/Email, Purchase History) |
| D19 | **Device edits and actions** from the window: rename, remove, notes text, ping, Delete account (typed email + password) | `Stores.swift`, `PortalAPI.swift` | hub | Other Data (device names/notes, user-entered); account deletion is the 5.1.1(v) flow |

Not sent by the Mac app (checked):

- Wi-Fi details (SSID, BSSID, signal): skipped in-process (`desktop_darwin.go`, `if !p.inProcess { snap.WiFi = … }`).
- Serial number, computer name, hardware overview: need `system_profiler` /
  `scutil`, refused embedded.
- Local user accounts (`WUSP_OSUsers`): disabled embedded (`osusers_backend.go:27`).
- LLDP/MNDP link discovery: no listeners on macOS (`linkdiscovery/listeners_other.go`).
- GNSS / precise location: no Mac collector; no Core Location use.
- Crash reports, analytics, advertising: no SDK in `go.mod` or the Swift
  package; no crash upload code. `diaglog` writes only to the local log.
- Ask AI, payments, support messages: not in the app (console / email only).
  The Wantastic window's Billing page only **reads** the plan and status.

Collected **outside** the app but linked to the same account (sign-up on the
web console): name, email, phone number (SMS-verified), password hash,
billing status and Stripe card brand/last 4, Ask AI history, support email.

## 2. Answers to enter in App Store Connect

**"Do you or your third-party partners collect data from this app?" → Yes.**

For every row: **Linked to the user: Yes. Used for tracking: No.** Purpose:
**App Functionality** only (Apple's definition includes authentication,
fraud prevention and security). No row uses Analytics, Product
Personalization, Developer's Advertising or Marketing, Third-Party
Advertising, or Other Purposes.

| Apple category → type | Answer | Covers | Confidence |
|---|---|---|---|
| Contact Info → Name | **Collected** | Account name | Collected on the web, linked to the device the app enrols. Conservative answer; see mismatch 8. |
| Contact Info → Email Address | **Collected** | Sign-in (also typed in the Wantastic window, D16), notices | Certain now that the app has its own sign-in. |
| Contact Info → Phone Number | **Owner/lawyer decision** | SMS check at sign-up | Collected only on the web; required today. If it becomes optional (compliance gap #2) it is still collected when given. Recommend **Collected** unless the lawyer says web-only data may be left out. |
| Identifiers → User ID | **Collected** | D4 | Certain. |
| Identifiers → Device ID | **Collected** | D1, D2, D3, D9 MACs | Certain. Not an advertising identifier. D2 is a random per-install ID now, not a hardware ID; the row stays Collected. |
| Location → Coarse Location | **Collected** | City/country estimated on the hub from D12's public IP (local DB-IP City Lite database only; blank on a miss) | Certain if the estimate is stored per device [TO CONFIRM on the hub, as the draft says]. The paths read so far cache it per IP address, not per device (mismatch 11). If it is computed only for display and not stored against the device, answer Not collected. |
| Location → Precise Location | **Not collected** *(by this app)* | — | The Mac has no GNSS collector. GNSS from routers is collected by the router agent, not this app. |
| Financial Info → Payment Info | **Owner/lawyer decision** | Stripe on the web | The app takes no payment. |
| Purchases → Purchase History | **Collected** (recommended) | Plan, subscription status and renewal date shown by the Wantastic window's Billing page (D18) | The app now reads and displays it, so answer Collected. Invoices stay on the web. Apple files this under **Purchases**, not Financial Info (see mismatch 9). |
| Diagnostics → Performance Data | **Not collected** | — | The speed test (D11) does not run in the Mac app. |
| Diagnostics → Other Diagnostic Data | **Collected** | D6, D12 | Certain. (D7 uptime is no longer sent.) |
| Diagnostics → Crash Data | **Not collected** | — | No reporter. Crash logs users share with developers through Apple are not counted as collection by the developer. |
| Usage Data → Product Interaction / Other Usage Data / Advertising Data | **Not collected** | — | No analytics. |
| User Content → Other User Content | **Collected** | D19 device notes and names typed in the Wantastic window | Device notes are free text the user enters in the app and the hub stores. Ask AI and config backups stay console-only. Owner/lawyer may file this under Other Data instead; Collected is the conservative answer. |
| User Content → Customer Support | **Not collected** *(by this app)* | — | No in-app support form. |
| Browsing History | **Not collected** | — | Without an exit node only private-network names reach the hub (D13). With an exit node all DNS names pass through the hub's resolver in memory and are not stored or logged. Relayed traffic is kept in memory only. |
| Search History, Contacts, Health & Fitness, Sensitive Info, Emails or Text Messages, Photos or Videos, Audio, Gameplay, Credit Info, Other Financial Info, Physical Address, Other User Contact Info, Environment Scanning, Hands, Head | **Not collected** | — | |
| Other Data → Other Data Types | **Collected** | D5, D8, D9 (interfaces, IPs) | Certain. |

Privacy Policy URL: `https://console.wantastic.app/privacy` (see
`listing.md` for the host mismatch and the placeholder page).

## 3. Mismatches with the legal draft

The legal draft is `docs/legal/app-privacy-label.md` (v0.1). Numbered by
severity.

Mismatches 1, 2, 5 and 12 are **resolved in code** (owner chose the
compliant option, Dec 2026): speed test and neighbour table off in the Mac
app, DNS split to tenant names, ipwho.is fallback removed from the hub. The
original findings are kept below for the record.

1. **(Resolved: speed test off in the Mac app.) Performance Data is not console-only.** The draft marks "Speed test
   results, device logs" as console-only. The Mac app's core runs a **daily,
   automatic speed test against speedtest.net** (D11) with no embedded-mode
   gate. Consequences: (a) the label must say Collected; (b) **Ookla
   (speedtest.net) is a third party that receives the Mac's IP address and is
   not listed in `privacy-policy.md` §9**; (c) guideline 5.4 says a VPN app
   "may not … disclose to third parties any data for any purpose" beyond the
   service, and an unasked, daily third-party measurement is hard to defend
   under that sentence; (d) it uses the user's bandwidth (up to 3 minutes a
   day) without asking, which matters on metered or tethered connections.
   Recommended: turn the speed test off in embedded mode (owner decision).
   Device logs: no Mac path, correctly not collected.
2. **(Resolved: neighbour table off in the Mac app.) LAN hosts are not console-only.** The draft lists "LAN hosts" under
   Other Data as console-only. The Mac app reads the Mac's ARP/NDP cache and
   sends other devices' IP and MAC addresses (D10), **on by default**. This
   is data about third parties' devices collected from a consumer Mac, with
   no in-app notice. Not verified: whether the routing-table sysctl
   (`NET_RT_FLAGS`/`RTF_LLINFO`) is allowed inside the App Sandbox; if it is
   refused, the collector reports a read error and sends nothing. Recommended:
   off by default in embedded mode, or disclosed on the consent screen
   (owner decision).
3. **Device ID row is incomplete.** The draft names "WireGuard public key and
   device ID assigned by Wantastic". The app also sends the **MAC addresses**
   of its wired interfaces (D9): stable hardware identifiers that survive
   reinstalling the app. Add them to the draft's row.
   (Settled since the first version of this file: the claim's hashed device
   ID (D2) no longer comes from the Mac's hardware UUID through `ioreg`.
   Embedded builds use a random ID in the App Group container
   (`internal/auth/deviceid.go`, `internal/embedcore/api.go`), so no
   subprocess runs and `TestEmbeddedRunsNoCommands` now covers `claim.wait`
   and `config.from_claim`. The draft's wording "device ID assigned by
   Wantastic" fits D2 as it is now.)
4. **Other Data row is missing items.** The Mac's own row should list
   hostname, all interface addresses (LAN IPs included), interface MACs and
   time zone (uptime is no longer sent from the Mac app), not only "device name, OS and version, public IP
   and port, overlay IP".
5. **(Resolved: only tenant names go to the hub.) DNS is not mentioned anywhere.** While connected, every DNS query the
   Mac makes goes to the hub, which forwards non-tenant names to Cloudflare's
   public resolver 1.1.1.1 (D13). The label is still "Browsing History: Not
   collected" because nothing is stored, but `privacy-policy.md` §4 ("How
   your traffic moves") and §9 (providers) and the 5.4 declaration say
   nothing about DNS. Cloudflare's public resolver is not acting as
   Wantastic's processor under the Cloudflare contract listed in §9 [TO
   CONFIRM with the lawyer]. Recommended: disclose it, or resolve upstream
   without a third party, or use `dns_match_domains` so only tenant names go
   to the hub (owner decision; changes product behaviour). Built: split DNS
   with `matchDomainsNoSearch = true`. Remaining: with an **exit node** all
   DNS goes to the hub and on to 1.1.1.1 (D13); the consent text says DNS
   goes to our server then, but neither it nor the policy names Cloudflare
   as the upstream resolver ([OWNER] in `checklist.md`).
6. **Precise Location must be "Not collected" for this app.** The draft's
   "(console-only)" row would be answered Collected if the app "embeds the
   console". The app now embeds part of it (the Wantastic window), but no
   map, topology or router location view, and the Mac has no GNSS source. The Mac app's label
   should not declare Precise Location. (A separate router/agent product would
   carry its own disclosure.)
7. **Crash Data and Product Interaction confirmed Not collected.** The draft
   has both as [TO CONFIRM]. Confirmed: no crash reporter, no analytics, no
   SDK.
8. **Contact info collected on the web.** The draft lists Name, Email and
   Phone as collected. The app's own sign-in (the Wantastic window, D16) now
   asks for the email; name and phone are still only asked on the web. Apple's guidance on data collected
   only on a website but linked to the app's account is not clear to me; I
   did not find an Apple rule that settles it. Name and Email are answered
   Collected here as the safe choice; Phone, Payment Info and Purchase
   History are left to the lawyer.
9. **Category name.** The draft files Purchase History under "Financial
   Info". In App Store Connect it is under **Purchases**.
10. **Customer Support and Other User Content.** The draft's rows depend on
    "whether Ask AI / support is reachable from the macOS app". It is not:
    Customer Support is Not collected. Other User Content is now Collected
    because the Wantastic window edits device notes (D19).
11. **Coarse Location stays [TO CONFIRM]** exactly as in the draft: whether
    the hub stores the IP-derived city per device. Partly checked in the hub
    code (production not contacted): on the peer-list path
    (`endpointCountryForPeer`, `internal/grpc/topology_advanced.go`, called
    from `tenant_service.go` for every peer endpoint) the country name and
    code are kept in an **in-memory** cache per IP (7 days; 15 minutes after a
    failed lookup), and the topology lookups (`cachePublicIPLocation`) write
    the full estimate (coordinates, city, region, postal code, provider) to
    **Redis**, keyed by a SHA-256 of the IP, for 7 days (only located
    entries; key `topology:geoip:v4`). Both are per IP address, not written to a device row.
    Whether any other path stores a location against the device in Postgres
    was not checked and stays [TO CONFIRM].
12. **(Resolved: hub fallback and RDAP/registry lookups removed; MMDB
    only, blank on a miss, no ISP/ASN. The MMDB is DB-IP City Lite, not
    MaxMind; §5.3 corrected.) The hub sends
    device public IPs to ipwho.is.** `privacy-policy.md` §5.3
    says the location estimate uses local MaxMind copies and "No data is
    sent". In the hub code, when the local MMDB lookup misses or fails, the
    lookup falls back to the third-party HTTP service `https://ipwho.is/`
    with the public IP (`topologyGeoIPLookupBaseURL`,
    `topology_advanced.go:53`; `lookupPublicIPLocationPreferred` →
    `lookupPublicIPLocation`, line 1040). That path runs for every peer
    endpoint shown in the console (`endpointCountryForPeer`, in a background
    goroutine), the Mac's included. ipwho.is is not in the policy's §9
    provider list, and it sits badly with the 5.4 promise not to "disclose to
    third parties any data". Options (owner decision, `checklist.md` "Open
    decisions"; the first is a hub change): remove the HTTP fallback (MMDB
    only, blank country on a miss), or disclose ipwho.is in the policy §5.3
    and §9, the label and the consent screen.

## 4. Keep these three documents in step

The label, `privacy-policy.md` §5 and the consent screen
(`vpn-consent-screen.md`) must list the same categories. With the speed test
and neighbour table off, DNS split and the ipwho.is fallback removed:

- Performance Data is **Not collected**; LAN neighbours are not in Other Data.
- The consent screen says that only names in the user's private network are
  resolved by Wantastic's server and that other DNS stays on the user's
  resolver; the policy §4 should say the same [owner: policy text].
- §5.3 names the local database (DB-IP City Lite) and says no IP is sent to
  a geolocation service, an internet registry (RDAP/WHOIS) or any other
  third party (hub `topology_advanced.go`, `TestPublicIPLocationIsLocalOnly`).

If any of these is turned back on, restore the matching row, the
`PrivacyInfo.xcprivacy` entry and the consent text, and raise
`DataDeclaration.currentVersion`.

The `NSPrivacyCollectedDataTypes` in `PrivacyInfo.xcprivacy` mirrors the
"Collected" rows that come from the app's own code (User ID, Device ID,
Other Diagnostic Data, Other Data Types). Coarse Location
is derived on the hub and the contact rows are collected on the web; they
belong in the App Store Connect answers but not in the binary's manifest.
Update both together.
