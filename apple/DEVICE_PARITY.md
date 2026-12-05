# Device pages: web console to native parity (WUSP and RouterOS API)

Status of every WUSP and RouterOS API feature from the web console in the
native apps (Mac main window and the iPhone/iPad app). The web source of truth is
`ISPApp-TunnelHub/cmd/web/portal/console/src` (device pages, `components/device/wusp`,
`components/device/links`, `shared/components/wusp/WuspEasyMeshTab.svelte`,
`DeviceRouterOS.svelte`, `lib/*.ts`, `shared/store/wusp.ts`, `shared/store/routeros.ts`,
`shared/store/links.ts`, `shared/store/snapshot.ts`). The hub side is
`cmd/web/portal/pkg/wsgrpc` (`tenant_proxy.go`, `wusp_handler.go`, `routeros_handler.go`)
and `cmd/web/portal/snapshot_download.go`.

**Status values:**

- **Done**: native read and write, on the same console RPC the web uses.
- **Partial**: some of the feature is native; the rest is listed.
- **Gap**: not native. The reason is given.
- **Deviation**: native on purpose, but it behaves differently from the web.

Round 2 re-audited every row round 1 marked "Existing" by comparing its
fields and actions with the web component's source. Those rows now carry a
real status, and the re-audit found four gaps of its own (traffic history,
tag editing, port scan, and the overview's sparklines). Nothing was rendered
or run against a real device (see "Not verified").

**Where the code is:**

- Models and RPCs (Foundation only, unit tested), `Sources/WantasticDevicePages`:
  - Round 1: `WUSPWrites.swift`, `WUSPSettings.swift`, `DeviceBackups.swift`, `RouterOS.swift`, `DataModelBrowser.swift`, `SignalHistory.swift`.
  - `FiberOLT.swift`: the OLT model (`lib/oltFiber.ts`), the control schema and its grouping (`lib/oltControls.ts`), input validation, the settings cards' scopes.
  - `FiberONU.swift`: the ONU model (`lib/onuFiber.ts`) and its writes.
  - `WirelessLinks.swift`: `GetTenantLinks` and `SetTenantLinkAntenna` (`lib/linkMetrics.ts`, `shared/store/links.ts`).
  - `EasyMesh.swift`: nodes, links, clients, operations, the topology document.
  - `WMesh.swift`: the read-only WantasticMesh model and health (`lib/wantasticMesh.ts`).
  - `WiFiStationMetrics.swift`: per-client Wi-Fi metrics (`lib/wuspWiFiTelemetry.ts`).
  - `SnapshotDownloads.swift`: the backup file download ticket.
  - `SignalHistory.swift` now also decodes the tower card (carriers, neighbours, positions, timing advance).
  - Strings: `ParityStrings.swift`, `Parity2Strings.swift` (English, French, Spanish, German, Arabic).
- Views shared by Mac and iOS, `Sources/WantasticConsole/DeviceShared`. Round 2 moved the round-1 management views here from `WantasticMacUI`, so iOS gets the same pages:
  - `DeviceSettingsTab.swift`, `DeviceManageTabs.swift` (data model, backups, RouterOS), `HistoryCharts.swift`.
  - `FiberTab.swift`, `OLTControlsPanel.swift`, `OLTSettingsCards.swift`, `ONUViews.swift`, `LinksTab.swift`, `CellTowerCard.swift` (MapKit), `MeshTabs.swift` (EasyMesh, WantasticMesh, Wi-Fi client metrics), `DSComponents.swift` (cards, rows, confirmations with a typed word).
- Mac: `WantasticMacUI/DeviceTabs.swift` dispatches every tab. In `DevicePageView.swift` the tab strip's overflow menu now sits outside the scrolling chips, at the trailing edge, and shows the selected tab's name when that tab is in it. The selected chip scrolls into view.
- iOS: `DevicePageModel.managementTabs` is on (`iOS/DevicePagesScreen.swift`). `iOS/DevicePagesTabs.swift` pushes each management tab as a scrolling page with pull to refresh. The Wi-Fi and cellular lists get a toolbar link to the client metrics and to the tower page.
- Tests: `DeviceParityRPCTests.swift` (round 1) and `DeviceParityRound2Tests.swift` (round 2) in `Tests/WantasticDevicePagesTests`. Round 2 covers:
  - OLT rows keyed by instance, `offers`, the schema grouping and its limits, lenient schema parsing, and the web's static model (536 values, 60 tables; this one runs only when the hub repository sits next to this one);
  - ONU writes and the firewall delete arguments;
  - link and antenna bodies, tower neighbour ranges;
  - EasyMesh topology and refusing a cycle, WantasticMesh health;
  - OS account guards, client metric bounds, the data model filters;
  - the download ticket, the tab rules, catalog completeness.

**Rules followed in all of it:**

- Nothing runs on a timer. Data loads when a page or tab opens, after a write, or on Refresh (⌘R on the Mac, pull to refresh on iOS).
- One bounded exception, as on the web: an unacknowledged write is read back at most three times (after 3, 7 and 12 s).
- No radio action runs by itself: no scans and no spectral capture. EasyMesh "Discover neighbours" and the other agent actions run only when clicked.
- Destructive actions ask first. The ones the web guards with a typed word keep that word:
  - `DELETE`: delete an OS account, remove an ONU's authorisation, delete an ONU firewall rule;
  - `CLEAR`: clear the OLT log;
  - `RESTORE`: ONU or OLT factory restore;
  - `CONFIRM`: destructive commands from the OLT control schema;
  - `FLUSH`: empty an ONU firewall chain.
- A write control appears only when the device reports the path writable (or lists the operation) and the viewer may edit the device.
- Rows are keyed by their table instance, never by a reported serial, MAC or name.
- Every error offers Get help. No headers are in all caps.

## RPCs used

| RPC (service.method) | Request fields | Native caller |
|---|---|---|
| WUSPService.GetDeviceState | peer_id, account_id | `DeviceAPI.deviceState` |
| WUSPService.SyncDeviceState | peer_id, account_id | Refresh; after an add or delete; the EasyMesh tab's probe when it opens |
| WUSPService.SendSet / SendOperate / SendAdd / SendDelete / SendGet | as `shared/store/wusp.ts` | `DevicePageModel` |
| WUSPService.GetSupportedDM | peer_id, path_filters | Access flags when the snapshot has none; the Data model tab, once, when it opens |
| WUSPService.ListSnapshots / CreateSnapshot / DeleteSnapshot / ProvisionDevice | as `snapshot.ts` | Backups tab |
| TenantPortalService.GetTenantCellularTower | peer_id | Cellular: tower card, map, neighbours and signal history, in one call |
| TenantPortalService.GetTenantLinks | peer_id (public key, as the web) | Links tab, when it opens and on Refresh |
| TenantPortalService.SetTenantLinkAntenna | device_id, antenna{…, has_*} or clear | Links tab, antenna form |
| RouterOSService.GetOverview / ConfigureAccess / ListResource / AddResource / UpdateResource / DeleteResource | as round 1 | RouterOS tab |
| HTTP `POST /api/snapshot/download-ticket`, then `GET /api/snapshot/download?ticket=…` | id, artifact (`export` or `binary`), peer_id | Backups tab download buttons |

All of the console RPCs are on the portal allow-list (`tenant_proxy.go`). No hub or portal code changed.

## Device sections (web `DeviceDetail.svelte`)

| Web section | Native status | Notes |
|---|---|---|
| Overview | Partial | Native: system, CPU, memory, storage, speed test, addresses, remote access. The web's WUSP overview also draws interface and firewall traffic history (`Device.WUSP_TrafficTelemetry`, `lib/wuspTraffic.ts`) and Wi-Fi sparklines; those are gaps. The web's fiber and OS-account summary cards are full tabs natively |
| Information (name, tags, notes) | Partial | Rename and notes edit natively. Tags are shown but not editable; the web edits them (`DeviceInformation.svelte`). Gap, outside this round's list |
| Onboarding (`DeviceConfiguration`: enrolment tokens, RouterOS script) | Gap | Not WUSP or RouterOS API; outside this round's list |
| Backups | Done | Same gates as the web. **Download is native now.** The app asks the portal for a fresh single-use ticket, sending the console session it already holds (the `tenant_session` cookie, kept in the Keychain) with a same-origin `Origin`. It then saves the `.rsc` export or the binary `.backup` with the system save panel. Restore and delete ask first |
| WUSP | See the WUSP table | |
| RouterOS | Done | See the RouterOS section |
| Tools (ping, port scan, web page) | Partial | Ping, traceroute, web page and the remote-access check are native. The web's port scan (`lib/portScan.ts`) is not; gap, outside this round's list |
| Terminal (WebSSH) | Done, deviation | A native SSH terminal instead of the web's WebSSH |
| Winbox (saved Winbox accounts) | Partial | Winbox launches natively. Managing saved accounts (`TenantPeerService.*WinboxSession`) is a gap, outside this round's list |

## WUSP tabs (web `DeviceWusp.svelte`)

| Web tab / card | RPC | Native status | Notes |
|---|---|---|---|
| Overview: system, CPU, memory, storage, speed test | GetDeviceState | Done | |
| Overview: interfaces | GetDeviceState | Partial | Addresses, state, rates and counters are native. The traffic history chart is a gap (traffic telemetry) |
| Overview: Wi-Fi radios, SSIDs and stations | GetDeviceState | Done | |
| Overview: Wi-Fi per-station detail | GetDeviceState (`WUSP_WiFiTelemetry.Station.*`) | Done | Wi-Fi tab, "Clients". Every value the web shows (SNR, noise, PHY rates, expected and measured throughput, connected and idle time, retries, data, latency, loss, distance, interface, source), within the web's bounds. SNR, expected throughput, distance and retries are charted from the station's recorded history. On iOS this is a toolbar link from the Wi-Fi list |
| Overview: Wi-Fi radio and station history | GetDeviceState | Done | Round 1 |
| Overview: Wi-Fi spectrum capture | SendOperate (spectral) | Gap (deliberate) | Owner rule: no spectral or radio scans from the apps |
| Overview: cellular modem, signal, carriers | GetDeviceState | Done | |
| Overview: cellular signal history | GetTenantCellularTower | Done | |
| Overview: cell tower card, tower map, neighbour cells, distance | GetTenantCellularTower | Done, deviation | Operator, MCC/MNC, cell, TAC, EARFCN, RSRP/RSRQ/SINR/RSSI and carriers. Distance is geographic with a bearing, or from timing advance with its ±. A MapKit map shows the tower with its accuracy circle and the device. Neighbour cells show the web's estimated distance range (`neighborDistanceRange`). Same single call as the history. Deviation: MapKit supplies the map instead of the web's offline basemap; alternate towers are not drawn |
| Overview: GNSS card and map | GetDeviceState | Done | Coordinates, source and a MapKit map on the cellular page |
| Overview: firewall | GetDeviceState | Partial | Summary on the Firewall tab; rules (read and write) in Settings. The firewall traffic chart is a gap (traffic telemetry) |
| Fiber (OLT): status, health, ONU counts, attention | GetDeviceState | Done | Temperatures against the alarm limit; fan, CPU and memory with tones; offline, weak and critical counts |
| Fiber (OLT): port grid | GetDeviceState | Done | Tapping a PON port filters the ONU list |
| Fiber (OLT): ONU list, search, port filter, details | GetDeviceState | Done | Keyed by instance; 50 rows at a time with "Show more" |
| Fiber (OLT): ONU actions (restart, reset, turn on or off) | SendOperate `ONU.<Op>()` + `ONU.Index` | Done | Offered when the web offers them; each asks first |
| Fiber (OLT): description and line profile of an authorised ONU | SendSet `ProvisionedONU.{i}.Desc` / `.LineID` | Done | Changing the line profile asks first (it re-provisions) |
| Fiber (OLT): remove authorisation | SendOperate `ProvisionedONU.Delete()` + `OnuID` | Done | Typed `DELETE` |
| Fiber (OLT): optics (receive levels per PON port) | GetDeviceState | Done, deviation | One Swift Charts point chart per port, with rules at −24 and −27 dBm, instead of the web's strip |
| Fiber (OLT): line profiles, authorised ONUs | GetDeviceState | Done | |
| Fiber (OLT): alarms, OLT log, clear log | GetDeviceState; SendOperate `Management.Log.Clear()` | Done | Clearing asks for `CLEAR` |
| Fiber (OLT): schema-driven controls ("All settings") | SendSet / SendOperate | Done, deviation | See "OLT controls" below |
| Fiber (OLT): profiles editor, multicast, upgrades, discovered ONUs, member matrix, port statistics, command form | SendSet / SendOperate | Partial | Whatever the agent's control schema describes for these (values, tables, commands) is reachable through the schema-driven controls with the same limits and confirmations. The web's dedicated layouts are not ported, and no schema from a real OLT was checked to confirm it carries all of them |
| Fiber (ONU): optics, identity, PON counters, link and rogue state | GetDeviceState | Done | |
| Fiber (ONU): ports, WAN, Wi-Fi, clients, routes, DHCP leases, DNS, firewall rules | GetDeviceState | Done | Read on the Fiber tab; writes in Settings |
| Accounts (OS users): list and sessions | GetDeviceState | Done | Service and system accounts hidden, as on the web |
| Accounts: enable, disable, grant, revoke, delete (keep or remove home), sign a session out | SendOperate `WUSP_OSUsers.*()` | Done | Round 2 adds the web's guards. An action appears only when `SupportedOperations` lists it. It is refused for the agent's own account, a system account, or the last administrator. Delete needs the typed word `DELETE` |
| Accounts: add an account | SendOperate `CreateUser()` (NewName, NewFullName, NewAdministrator, Password) | Done | Asks first, with a warning for an administrator account. The password is cleared from the form once sent |
| Accounts: restart with a delay and a message | SendOperate `WUSP_OSUsers.Reboot()` (RebootDelay, RebootMessage) | Done | Now, or in 1, 5, 15 or 60 minutes. The confirmation says how many people are signed in |
| LAN (network neighbours) and its collection switch | GetDeviceState; SendSet | Done | |
| WantasticMesh | GetDeviceState | Done, read only (owner decision) | See "WantasticMesh" below |
| EasyMesh | SendOperate `EasyMesh.1.*()` | Done, deviation | See "EasyMesh" below |
| Settings: clock, DNS servers, agent DNS, DHCP pools, exit node, Wi-Fi, firewall rules, cellular, SMS, reboot, factory reset | SendSet / SendOperate / SendAdd / SendDelete | Done | Round 1. The SMS inbox refreshes on a click (deviation) |
| Settings: OLT cards (OLT, onboarding, ports, VLANs, protection, management) | SendSet / SendOperate | Done, deviation | See "OLT settings cards" below |
| Settings: ONU cards (ONU, Wi-Fi, ports, firewall, routes, DHCP/DNS, backup) | SendSet / SendOperate | Partial | See "ONU settings cards" below |
| Data model (search; all, reported, writable, read-only, objects) | GetDeviceState + GetSupportedDM | Done | Round 2 adds the "reported" (live) and "objects" filters. The tab reads the supported data model once when it opens and merges its objects and unreported values with the snapshot, as the web does. Read-only, as on the web |
| Snapshots | see Backups | Done | |

### OLT controls (web `WuspOltControls.svelte`)

- The schema is `ControlSchema` (`wusp-olt-controls/1`) from the snapshot. When the snapshot has none, the agent can be asked once with `DescribeControls()`, on a click.
- The schema is parsed leniently, like the web's `parseOltSchema`: an element needs only its `path`; a field of an unexpected type is dropped, not the element. It is parsed once with the snapshot, off the main actor; grouping the values (thousands on a big OLT) also runs off the main actor, again only when the snapshot changes.
- Sections are named by their section, else the last part of their OLT page route.
- Each page's values become controls by type and limits: a switch, a choice or a text field.
- Edits are drafts. They are reviewed together, then applied with one SendSet per page section, stopping at the first refusal (the web's `apply`). A risky change makes the review a warning.
- Tables list their rows, key column first. Rows are added and deleted with the page's own commands (for example `DeleteCommunity()` with its `Index` input), as on the web; the schema's per-table `addCommand` / `deleteCommand` fields are not used, as the web doesn't use them.
- Every command opens a form with its inputs, limits and effect. Destructive ones need `CONFIRM`. Outputs are shown when the command returns any.
- Values the schema doesn't model are listed read-only, by root. The agent's internal roots are hidden.
- Deviations:
  - generic controls instead of the web's curated widgets (port pictures, profile editors, clock pickers);
  - the web's 185 KB static read-only label model is not bundled, so without a schema the values show with their raw paths.

### OLT settings cards (web `SettingsOlt*.svelte`)

- The OLT card keeps the web's own controls: collect switch, automatic save, save configuration, back up (the text, to copy or share), restore from a file, restart, factory restore (`RESTORE`).
- Onboarding, ports, VLANs, protection and management are the schema-driven controls, scoped to their part of the model (`OLTSettingsCard.prefixes`).

### ONU settings cards (web `SettingsOnu*.svelte`)

- ONU: collect switch, back up the configuration or the network settings, restore from a file, restart, factory restore (`RESTORE`).
- Wi-Fi:
  - radio on or off, channel, width and mode; each network's name, password, hidden name and client limit;
  - applied together through `WLAN.Apply()` (a Set on an older agent);
  - only what the agent lists as writable, checked as the web checks;
  - restart Wi-Fi; disconnect a client.
- Ports: switch a port (asks first). WAN VLAN mode and VLAN id (asks first).
- Routes: add and delete (`Route.Add()` / `Route.Delete()`).
- DHCP and DNS: the DHCP switch (turning it off asks first) and restart; the DNS servers, edited and checked; restart DNS.
- Firewall: delete a rule with the web's `-t <table> -D …` arguments (`DELETE`); empty a chain (`FLUSH`).
- Gap: the web's guided firewall (protection level and the MAC, port and URL filter forms, through `Network.Firewall.Apply()` and `*.AddRule()`) is not ported.

### WantasticMesh (read only)

- Shown when the device reports wmeshd (`Device.WUSP_WantasticMesh.Installed`).
- Health follows the web's `meshHealth` (verified, relays silent, root answers, and so on). A relay's round trip counts as measured from `RTT` or `RTTP50`, as on the web. The page also shows state, role, active and silent nodes, backhaul, path in use and the round trip to the root.
- Every node shows its radios, and its links with signal, rate and direction.
- It writes nothing. No WantasticMesh Go or Svelte file and nothing in `~/wantasticmesh` was touched.

### EasyMesh (web `WuspEasyMeshTab.svelte`)

- Opening the tab runs the web's control-channel probe once: SyncDeviceState, then a re-read.
- Shows nodes, links and Wi-Fi clients.
- Quick actions run on a click, when the agent lists them: refresh topology, discover neighbours, announce topology, refresh radio capabilities.
- "Make this the controller" sends `SetMode(Controller)`. "Remove" a client sends `RemoveStation()`.
- A new layout is made by picking each node's parent. It is sent as the web's `ApplyTopology()` document (strict policy, depth from the root, the web's defaults). A layout with a loop or two roots is refused before anything is sent.
- Success needs the agent's `LastOperationStatus = Success`, as on the web.
- Deviation: parents are picked per node instead of on the web's drag-and-drop graph. Band, signal threshold and policy use the web's defaults.

## Wireless links (web `components/device/links`)

| Web feature | RPC | Native status | Notes |
|---|---|---|---|
| Link cards | GetTenantLinks | Done, deviation | Both ends: signal and chains, noise, SNR, CCQ, transmit power, antenna. Each way: rate, modulation, capacity, airtime. Plus distance, latency and loss, predicted signal, fade margin, Fresnel clearance, confidence. A "Links" tab on devices with Wi-Fi or a RouterOS workspace (the web shows the section on the overview). Loads when it opens and on Refresh |
| Antenna inputs (gain, height, transmit power; clear) | SetTenantLinkAntenna | Done | Ranges checked before saving. Offered for managed ends when the viewer may edit |
| Link history (recorded station history) | GetTenantLinks (`station_history`) | Done | Signal and noise on one dBm axis |
| Live refresh (`links_event` push, 15 s re-read) | websocket | Deviation | Not ported (no timers, no push subscription). Refresh re-reads |
| PtMP station table, km/mi switch | GetTenantLinks | Gap | Each link is a card; the separate station table and the miles setting are not ported |

## RouterOS API (web `DeviceRouterOS.svelte`)

Unchanged from round 1:

- Identity and status; access with the saved Winbox account or username, password, port and TLS.
- All 24 resources in the web's order, with search, a record table and an inspector.
- Add, edit and delete. Edit sends only the changed properties (deviation). Delete asks first.
- The background prefetch and the 22 s live refresh are not ported (no timers).

The RouterOS export and `.backup` download is now Done, in Backups.

### Owner-listed items

| Owner item | Where |
|---|---|
| Overview, interfaces, Wi-Fi and clients, cellular/5G, LAN, routes, firewall | The read tabs; writes in Settings |
| DHCP leases | "DNS & DHCP" tab; pools in Settings |
| Mesh | The WantasticMesh (read only) and EasyMesh tabs |
| Fiber OLT/ONU | The Fiber tab and the OLT / ONU settings cards |
| Links | The Links tab |
| Logs | The OLT log is on the Fiber tab; RouterOS logs are a RouterOS resource. The web has no other WUSP log tab |
| System/settings, actions | Settings tab |
| RouterOS backup / export | Backups: create, restore and download |
| RouterOS terminal / command | The SSH terminal (the web has no RouterOS command console) |
| RouterOS reboot | The web's RouterOS page has none; WUSP devices restart from Settings |

## iOS

- `managementTabs` is on. iOS shows Settings, Data model, Backups, RouterOS, Fiber, Links, EasyMesh and WantasticMesh with the shared pages, each pushed as a scrolling page. Pull to refresh re-syncs the device on the snapshot pages, and re-reads its own data on RouterOS, Links and Backups.
- Phone layout: rows put their controls under the title when they don't fit beside it; sheets take the screen's width; the RouterOS resource rail becomes a menu and its table keeps three columns; the Data model filters become a menu when the segments don't fit. None of this was rendered.
- The Wi-Fi tab has a toolbar link to the client metrics and history; the cellular tab has one to the tower card, maps, neighbours and signal history.
- The iOS generic build compiles.

## Open gaps

- **Wi-Fi spectrum capture**: deliberate (owner rule).
- **Traffic telemetry history** (`Device.WUSP_TrafficTelemetry`, web `lib/wuspTraffic.ts`): the web overview's interface and firewall traffic charts and its Wi-Fi sparklines are not drawn natively. Found by the re-audit.
- **ONU guided firewall**: the protection level and the MAC, port and URL filter forms (`Network.Firewall.Apply()`, `*.AddRule()`). Raw rule delete and chain flush are native.
- **OLT curated layouts and the static label model**: every value and command is reachable through the schema-driven controls, but not in the web's dedicated layouts; without a schema, raw paths show instead of the static model's labels.
- **Links**: no PtMP station table, no km/mi switch, no live push.
- **Outside this round's list** (found or kept by the re-audit): onboarding (enrolment tokens, RouterOS script), saved Winbox accounts, tag editing, port scan.
- **Hub note (no change made)**: `tenantValidationConfig()` in `tenant_proxy.go` does not list `RouterOSService.ConfigureAccess`. The validator is not active today; turning it on would break native RouterOS access.

## Not verified

- Nothing ran against a real hub, portal or device. The RPC shapes come from the proto, the portal handlers and the web stores, and only unit tests check them.
- The download ticket is untested against the live portal. Its same-origin check compares `Origin` with the request's host; the app sends the console's origin to the console's host, so it should pass.
- No view was rendered on screen (no app launch, no screenshots). Layout, sheets, MapKit maps and Swift Charts are unverified on both platforms.
- The OLT control schema handling follows `lib/oltControls.ts` and a hand-written test fixture, not a schema captured from a real OLT.

## Round 3 (review findings and owner feedback)

Closed natively:
- Account identity: a console device and this Mac's VPN are matched by `AccountIdentity` (tunnel peer by key in either spelling, the console's list of this account's devices, tenant IDs, then the overlay subnet). The core lists peer keys in hex and only its punched peers, so the old check blocked same-account devices such as an OLT. Unknown never blocks; tools show a warning instead. The account's display name never shows "Account N" or the hub's "tenant-…" ID (window, tray, iOS).
- Who can reach whom (Access control): `GetTenantAccessMatrix` / `SetTenantPairAccess` grid with a confirmation sheet, optimistic update with rollback, the carve-out check (`CheckTenantAccess` reason `carve_out`) before any block, keyboard navigation and VoiceOver labels. Rule switches ask before applying and carry their rule name for VoiceOver.
- Account: company and language in Profile, passkeys (list, rename, remove), alert recipients, onboarding keys (create, copy key or install command, delete).
- RouterOS devices without WUSP details show the RouterOS overview instead of an error; no "Last reported —".

Gaps (with reason):
- Passkey creation: needs WebAuthn for wantastic.app (associated domain); opens the browser.
- Overview traffic over time: the hub returns totals only (`GetTenantDashboardSummary`), no time series; the card shows the period ("since connected") and the busiest-devices bars.
- iOS Access matrix: iOS has no native Access control page yet (it opens the web).
- Wi-Fi spectrum capture: not ported (owner rule: no spectral or radio scans).
- Hub: `tenantValidationConfig()` does not list `RouterOSService.ConfigureAccess`.
- Portal: billing opens unmarked; the console redirects app-marked sessions away from checkout. With web checkout everywhere, the portal redirect would need to allow app sessions (portal change, not made here).
