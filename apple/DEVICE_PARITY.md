# Device pages: web console to native parity (WUSP and RouterOS API)

Status of every WUSP and RouterOS API feature from the web console in the
native Mac app. The web source of truth is
`ISPApp-TunnelHub/cmd/web/portal/console/src` (device pages, `components/device/wusp`,
`DeviceRouterOS.svelte`, `shared/store/wusp.ts`, `shared/store/routeros.ts`,
`shared/store/snapshot.ts`). The hub side is `cmd/web/portal/pkg/wsgrpc`
(`wusp_handler.go`, `routeros_handler.go`).

**Status values:**

- **Done**: native read and write, on the same console RPC the web uses.
- **Partial**: some of the feature is native; the rest is listed.
- **Gap**: not native yet. The reason is given.
- **Deviation**: native on purpose, but it behaves differently from the web.
- **Existing**: built in an earlier step and not re-audited in this one.

**Where the code is:**

- Shared module (`Sources/WantasticDevicePages`):
  - `WUSPWrites.swift`: SendGet, SendSet, SendOperate, SendAdd, SendDelete and GetSupportedDM.
  - `WUSPSettings.swift`: the settings cards' models.
  - `DeviceBackups.swift`: the snapshot RPCs.
  - `RouterOS.swift`: the RouterOS API and its workspace model.
  - `DataModelBrowser.swift`: the data model tab.
  - `SignalHistory.swift`: decodes the Wi-Fi history blocks and calls `GetTenantCellularTower`.
  - `DevicePageModel`: page writes, run one at a time per device.
  - `ParityStrings.swift`: strings in English, French, Spanish, German and Arabic.
- Mac views: `Sources/WantasticMacUI/DeviceSettingsTab.swift`, `DeviceManageTabs.swift` and `HistoryCharts.swift` (Swift Charts).
- Tests: `Tests/WantasticDevicePagesTests/DeviceParityRPCTests.swift` covers:
  - the mapping of every request and reply;
  - access flags surviving a refresh;
  - pending-write read-back;
  - per-row failure marking;
  - the backup gates;
  - the history decoders.

**Rules followed in all of it:**

- Nothing runs on a timer. Data loads when a page opens, when a tab is clicked, after a write, or on Refresh.
- One bounded exception, as on the web: when the device doesn't acknowledge a write, the app reads those paths back at most three times (after 3, 7 and 12 s), then shows the device's real values.
- Destructive actions ask for confirmation first.
- A write control appears only when the device reports the path as writable and the viewer may edit the device.
- Every error offers Get help. A failed write shows its message on the row, card or sheet where it happened.
- No headers are in all caps.

## RPCs used

| RPC (service.method) | Request fields | Native caller |
|---|---|---|
| WUSPService.GetDeviceState | peer_id, account_id | `DeviceAPI.deviceState` (existing) |
| WUSPService.SyncDeviceState | peer_id, account_id | Refresh; after an add or delete |
| WUSPService.SendSet | peer_id, params[{path,value}] | `DevicePageModel.set` |
| WUSPService.SendOperate | peer_id, command_path, input_params | `DevicePageModel.operate` |
| WUSPService.SendAdd | peer_id, object_path, params | `DevicePageModel.add` |
| WUSPService.SendDelete | peer_id, paths | `DevicePageModel.delete` |
| WUSPService.SendGet | peer_id, paths | Pending-write read-back (`DevicePageModel.confirmPending`) |
| WUSPService.GetSupportedDM | peer_id, path_filters | `loadAccessIfNeeded`, only when the stored snapshot carries no access flags |
| WUSPService.ListSnapshots / CreateSnapshot / DeleteSnapshot / ProvisionDevice | as `snapshot.ts` | Backups tab (the web pages don't rename, so UpdateSnapshot isn't used) |
| TenantPortalService.GetTenantCellularTower | peer_id (public key) | Cellular tab, signal history chart |
| RouterOSService.GetOverview / ConfigureAccess / ListResource / AddResource / UpdateResource / DeleteResource | peer_id, resource (numeric enum), id, fields, username/password/port/use_tls/use_saved_winbox | RouterOS tab |

All of these services are on the portal allow-list (`tenant_proxy.go` `handleMessage`).
The unary `RouterOSService` methods are in `routeros_handler.go` and use the
same share-permission checks as the web's stream: `view_peers` to read, and
`manage_winbox` to change access. This port needed no hub or portal change.

## Device sections (web `DeviceDetail.svelte`)

| Web section | Native status | Notes |
|---|---|---|
| Overview | Existing | |
| Information (name, tags, notes) | Existing | `InformationTab` |
| Onboarding (`DeviceConfiguration`: enrolment tokens, RouterOS script) | Gap | Not WUSP or RouterOS API; out of scope for this step |
| Backups | Partial | Same gates as the web. The list shows this device's backups (by id or public key; rows with no source peer match by name). Create appears only with WUSP data. Restore (asks first) appears only for a stored WUSP snapshot. Delete asks first. RouterOS devices get the web's note that their backups come from the onboarding scheduler. Download of a RouterOS export or `.backup` is a gap: the web uses the portal's HTTP `/api/snapshot/download-ticket`, which is not a console RPC, so the native console has no session for it. The tab says to use the web console for downloads |
| WUSP | See the WUSP table below | Tabs appear when the device has fresh WUSP data, using the web's visibility rules |
| RouterOS | Done (see the RouterOS table) | The tab appears by the web's `supportsRouterOSWorkspace` rule: a MikroTik (fingerprint, port 8728/8729, or the device family) with no confirmed WUSP data |
| Tools (ping, port scan, web page) | Existing | |
| Terminal (WebSSH) | Existing | Native SSH terminal |
| Winbox (saved Winbox accounts) | Existing, partial | Winbox launches natively. Managing saved accounts (`TenantPeerService.*WinboxSession`) is not part of this step |

## WUSP tabs (web `DeviceWusp.svelte`)

| Web tab / card | RPC | Native status | Notes |
|---|---|---|---|
| Overview: system, CPU, memory, storage, speed test | GetDeviceState | Existing | Overview tab |
| Overview: interfaces | GetDeviceState | Existing | Interfaces tab |
| Overview: Wi-Fi radios, SSIDs and stations | GetDeviceState | Existing | Wi-Fi tab |
| Overview: Wi-Fi radio and station history (clients, channel use, throughput, noise, latency, signal, link rate) | GetDeviceState (`WUSP_WiFiTelemetry.*.History` blocks the device records) | Done, partial | Wi-Fi tab, "Wi-Fi history": one Swift Charts chart per radio, one for a chosen client, with a metric picker and a hover value. The web's per-station detail grid (distance, retries, expected throughput, SNR) isn't charted |
| Overview: Wi-Fi spectrum capture | SendOperate (spectral capture) + SendGet | Gap (deliberate) | Owner rule: no spectral or radio scans from the apps |
| Overview: cellular modem, signal, carriers | GetDeviceState | Existing | Cellular tab |
| Overview: cellular signal history | TenantPortalService.GetTenantCellularTower (hub-stored) | Done | Cellular tab, "Signal history": RSRP, RSRQ, SINR or RSSI over time. One call when the tab opens |
| Overview: cell tower card and map, neighbour cells, distance, GNSS map | GetTenantCellularTower + basemap | Gap | The serving cell (technology, band, PCI, cell) shows above the chart. The tower card, the maps and the neighbour list aren't ported |
| Overview: firewall summary | GetDeviceState | Existing | Firewall tab |
| Fiber (OLT): port grid, ONU list, optics, RX bars, profiles, multicast, upgrades, discovered ONUs, member matrix, command form, schema-driven OLT controls | SendSet / SendOperate / SendAdd / SendDelete | Gap | About 40 components and a 1,200-line schema-driven controls panel; it needs its own port. No RPC is missing: the native layer already sends all four write calls. The Data model tab shows every OLT value, read-only |
| Fiber (ONU): port diagram, Wi-Fi, ports, firewall, routes, DHCP/DNS | same | Gap | Same reason as the OLT |
| Accounts (OS users): list and sessions | GetDeviceState | Existing | Users tab |
| Accounts: enable, disable, grant or revoke administrator, delete (keep or remove the home folder), sign a session out | SendOperate `Device.WUSP_OSUsers.*()` | Done | Settings, Accounts card. Every action asks first |
| LAN (network neighbours) | GetDeviceState | Existing | LAN tab |
| LAN collection switch | SendSet `Device.WUSP_Neighbors.Enable` | Done | Settings, Network neighbours |
| WantasticMesh | GetDeviceState + SendSet / SendOperate | Gap (lead's choice) | The web tab is being reworked in the hub working tree right now (uncommitted). Two options: port it once that lands, or add a read-only Swift view now (the rules allow it; only the hub's `internal/wusp/*wantasticmesh*` and `~/wantasticmesh` are off limits). No WantasticMesh code was touched |
| EasyMesh | SendOperate (topology, remove station, mode, actions) | Gap | Needs the web's EasyMesh control-channel probe flow. Not ported in this step |
| Settings: clock (network time on or off, NTP servers) | SendSet | Done | |
| Settings: DNS servers (TR-181 `Device.DNS.Client.Server`) | SendSet | Done | The address is checked before it is written |
| Settings: agent DNS (`Device.WUSP_DNS`, automatic or manual, up to 4) | SendSet | Done | |
| Settings: DHCP pools (enable, lease time) | SendSet | Done | |
| Settings: exit node (offer, use one) | SendSet | Done | |
| Settings: Wi-Fi radios (on, automatic channel, channel, width, standards, power) and networks (name, on, show name) | SendSet | Done | |
| Settings: firewall rules (edit, add, delete) | SendSet / SendAdd / SendDelete | Done | Delete asks first. Add and delete re-read the device |
| Settings: cellular (radio mode, SIM slot, IMEI override, APN, GNSS start/stop/read, writable TR-181 controls) | SendOperate / SendSet | Done | The IMEI change asks first |
| Settings: SMS (inbox, send, delete) | SendOperate SendSMS / ListSMS / DeleteSMS | Done, with a deviation | The web refreshes the inbox on a timer. Native refreshes when you click Refresh, and after a send or delete. Delete asks first |
| Settings: reboot, factory reset | SendOperate `Device.Reboot()` / `Device.FactoryReset()` | Done | Reboot asks once. Factory reset asks twice, as the web does |
| Settings: OLT cards (system, onboarding, ports, VLANs, protection, management) | SendSet / SendOperate | Gap | Same reason as the Fiber tab |
| Settings: ONU cards (ONU, Wi-Fi, ports, firewall, routes, DHCP/DNS, backup) | SendSet / SendOperate | Gap | Same reason as the Fiber tab |
| Data model (search; filters for all, writable, read-only) | GetDeviceState (+ GetSupportedDM) | Done | Read-only, as on the web. The web's "objects" and "live" filters are not shown. Groups are capped at 400 rows each, and a search narrows the list |
| Snapshots | see Backups | Partial | Same as Backups |
| Every write | SendSet | Done | A write the device doesn't acknowledge is shown as "waiting", read back, then confirmed or reverted with an explanation (the web's `confirmSetFromDevice`). Access flags from GetSupportedDM survive later re-reads |

## RouterOS API (web `DeviceRouterOS.svelte`)

| Web feature | RPC | Native status | Notes |
|---|---|---|---|
| Identity, version, board, API status | GetOverview | Done | The header also shows uptime and CPU load from `system_resource` |
| Access: use the saved Winbox account | ConfigureAccess `use_saved_winbox` | Done | |
| Access: username and password, port, TLS | ConfigureAccess | Done | The password is cleared from the form once it is sent |
| Change sign-in once ready | ConfigureAccess | Done | |
| All 24 resources, in the web's order: interfaces, addresses, routes, bridge, wireless, neighbours, DHCP, DNS, firewall, services, users, queues, VPN, routing, packages, files, TR-069, certificates, logs, scripts, scheduler, SNMP, containers, health | ListResource | Done | A resource loads when you click it. Its count shows once it has loaded |
| Background prefetch of 8 core tables | ListResource | Deviation | Not ported: tables load on click (no timers) |
| Live refresh every 22 s | stream `refresh` | Deviation | Not ported: there is a Refresh button and ⌘R |
| Search records | client side | Done | |
| Record table (first 8 properties) and properties inspector | ListResource | Done | Shows at most 500 rows; search narrows the list |
| Add a record (property/value editor) | AddResource | Done | |
| Edit a record | UpdateResource | Done, with a deviation | Sends only the properties you changed, so read-only RouterOS properties (`running`, `dynamic`) are never written back. The web sends every property |
| Delete a record | DeleteResource | Done | Asks first |
| Added, updated, deleted and access-saved notices | — | Done | |
| Wireless links section (link cards, antenna inputs, link history) | TenantPortalService.GetTenantLinks / SetTenantLinkAntenna + `links_event` | Gap | Not ported in this step. Both RPCs are allow-listed; the web also re-reads on a timer, which native would replace with load on open |

### Owner-listed WUSP items

| Owner item | Where |
|---|---|
| Overview, interfaces, Wi-Fi and clients, cellular/5G, LAN, routes, firewall | Existing read tabs. Writes are in Settings |
| DHCP leases | Existing "DNS & DHCP" tab (leases). Pools are in Settings |
| Mesh | Gap (see WantasticMesh and EasyMesh) |
| Fiber OLT/ONU | Gap (see Fiber) |
| Links | Gap (see Wireless links) |
| Logs | The web has no WUSP log tab. RouterOS logs are a RouterOS resource |
| System/settings, actions | Settings tab, including restart and factory reset |

### Owner-listed RouterOS items not in the web console

| Owner item | Status |
|---|---|
| Interfaces, IP addresses, routes, firewall, DHCP, wireless, queues, users, logs | Done, as RouterOS resources |
| CAPsMAN | The web has no CAPsMAN page; it appears only where `wireless` returns it |
| System resources | Done, in the header (uptime, CPU). The `health` resource is also available |
| Terminal / command | The web has no RouterOS command console. Native has the SSH terminal (earlier step) |
| Backup / export | Done through Backups (create and restore). Download is a gap (see above) |
| Reboot | The web's RouterOS page has no reboot. On WUSP devices it is Settings, Restart |

## Not covered in this step

- **iOS:** the shared models and RPCs are in place. The iOS device pages don't show the management tabs yet (`DevicePageModel.managementTabs` is false there). The iOS tab `switch` statements were updated for the new cases, but neither gate (`swift test`, Mac build) compiles iOS.
- **Charts:** the Wi-Fi and cellular history charts use Swift Charts. Each has one value axis and 1.5 pt lines; points show for short series. There is a hover rule with the values, and a legend only when two series share the axis (download and upload, transmit and receive). Colours are system blue and orange, so they follow light and dark mode. The palette was not run through the dataviz `validate_palette.js`.
- **Rendering:** nothing was run against a real hub or device, and the new views were never rendered on screen. Only the two gates ran.
