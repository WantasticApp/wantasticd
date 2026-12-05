import Compression
import Foundation
import Testing
@testable import WantasticDevicePages
import WantasticConsoleAPI
import WantasticKit

// The RPC request/response mapping of the WUSP writes, device backups and
// the RouterOS API (DEVICE_PARITY.md): the bodies match what the web console
// sends, and protojson replies decode.

private func json(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// Records each call and answers from a script.
private final class FakeAPI: DeviceAPI, @unchecked Sendable {
    struct Call { let service: String; let method: String; let body: [String: Any] }
    private let lock = NSLock()
    private var _calls: [Call] = []
    var replies: [String: String] = [:]
    var state: WUSPDeviceState?

    var calls: [Call] { lock.withLock { _calls } }

    func deviceState(publicKey: String) async throws -> WUSPDeviceState? { state }
    func syncDeviceState(publicKey: String) async throws {}
    func listDeviceStates() async throws -> [WUSPDeviceState] { [] }
    func hubPing(peerID: String, count: Int) async throws -> AsyncThrowingStream<PingEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func rpc(_ service: String, _ method: String, json: Data, timeout: Duration) async throws -> Data {
        let body = (try? JSONSerialization.jsonObject(with: json) as? [String: Any]) ?? [:]
        lock.withLock { _calls.append(Call(service: service, method: method, body: body)) }
        return Data((replies[method] ?? #"{"success":true}"#).utf8)
    }
}

// MARK: - WUSP writes

@Test func wuspSetRequestMatchesWeb() throws {
    let body = try json(WUSPRPC.setRequest(peerID: "KEY=", params: [WUSPParam(" Device.WiFi.Radio.1.Channel ", "36")]))
    #expect(body["peer_id"] as? String == "KEY=")
    let params = try #require(body["params"] as? [[String: String]])
    #expect(params == [["path": "Device.WiFi.Radio.1.Channel", "value": "36"]])
}

@Test func wuspPathsRejectWhatTheWebRejects() {
    #expect(throws: WUSPPathError.operationNotAllowed("Device.Reboot()")) { try WUSPRPC.setRequest(peerID: "K", params: [WUSPParam("Device.Reboot()", "")]) }
    #expect(throws: WUSPPathError.templateInstance("Device.WiFi.Radio.{i}.Channel")) { try WUSPPaths.parameter("Device.WiFi.Radio.{i}.Channel") }
    #expect(throws: WUSPPathError.empty) { try WUSPPaths.parameter("  ") }
    #expect(throws: WUSPPathError.notAnOperation("Device.Reboot")) { try WUSPPaths.operation("Device.Reboot") }
    #expect(throws: WUSPPathError.missingObject("Reboot()")) { try WUSPPaths.operation("Reboot()") }
    #expect((try? WUSPPaths.object("Device.Firewall.Chain.1.Rule")) == "Device.Firewall.Chain.1.Rule.")
    #expect(WUSPPaths.isReadOnlyOperation("Device.WUSP_CellularControl.Interface.1.ListSMS()"))
    #expect(!WUSPPaths.isReadOnlyOperation("Device.Reboot()"))
}

@Test func wuspOperateAddDeleteRequests() throws {
    let op = try json(WUSPRPC.operateRequest(peerID: "K", command: "Device.WUSP_OSUsers.DisableUser()",
                                             inputs: [WUSPParam("Device.WUSP_OSUsers.Target", "bob")]))
    #expect(op["command_path"] as? String == "Device.WUSP_OSUsers.DisableUser()")
    #expect((op["input_params"] as? [[String: String]])?.first?["value"] == "bob")

    let add = try json(WUSPRPC.addRequest(peerID: "K", objectPath: "Device.Firewall.Chain.2.Rule", params: FirewallRuleDraft().params))
    #expect(add["object_path"] as? String == "Device.Firewall.Chain.2.Rule.")
    #expect((add["params"] as? [[String: String]])?.map { $0["path"] ?? "" } == ["Target", "Protocol"])

    let del = try json(WUSPRPC.deleteRequest(peerID: "K", paths: ["Device.Firewall.Chain.2.Rule.3."]))
    #expect(del["paths"] as? [String] == ["Device.Firewall.Chain.2.Rule.3."])
}

@Test func wuspOutcomeFollowsResultStateThenLegacyFlag() throws {
    #expect(try WUSPRPC.decodeSet(Data(#"{"success":true}"#.utf8)) == .success)
    #expect(try WUSPRPC.decodeSet(Data(#"{"error":"denied"}"#.utf8)) == .failed("denied"))
    // A lost acknowledgement: not an error.
    #expect(try WUSPRPC.decodeSet(Data(#"{"success":false,"result":{"state":"pending","code":"WUSP_TIMEOUT"}}"#.utf8)) == .pending)
    #expect(try WUSPRPC.decodeSet(Data(#"{"success":true,"result":{"state":"error","message":"Read-only"}}"#.utf8)) == .failed("Read-only"))
    #expect(try WUSPRPC.decodeDelete(Data("{}".utf8)) == .failed("Delete failed"))
}

@Test func wuspOperateReplyHidesBlobsAndReadsModemStatus() throws {
    let ok = try WUSPRPC.decodeOperate(Data(#"{"success":true,"output_params":[{"path":"Device.WUSP_ONU.Config","value":"blob"},{"path":"Device.X.Y","value":"1"}]}"#.utf8))
    #expect(ok.outcome == .success)
    #expect(ok.outputs == [WUSPParam("Device.X.Y", "1")])
    let modem = try WUSPRPC.decodeOperate(Data(#"{"success":true,"output_params":[{"path":"Device.WUSP_CellularControl.Interface.1.LastCommandStatus","value":"Error"},{"path":"Device.WUSP_CellularControl.Interface.1.LastCommandOutput","value":"SIM busy"}]}"#.utf8))
    #expect(modem.outcome == .failed("SIM busy"))
    let add = try WUSPRPC.decodeAdd(Data(#"{"success":true,"instance_path":"Device.Firewall.Chain.1.Rule.4.","created_paths":["Device.Firewall.Chain.1.Rule.4."]}"#.utf8))
    #expect(add.instancePath == "Device.Firewall.Chain.1.Rule.4.")
    #expect(add.createdPaths.count == 1)
}

@Test func supportedDMDecodesAndMergesAccess() throws {
    let entries = try WUSPRPC.decodeSupportedDM(Data(#"{"success":true,"entries":[{"path":"Device.WiFi.Radio.{i}.Channel","access":"readWrite","type":"unsignedInt"},{"path":"Device.WiFi.Radio.{i}.","access":"readOnly","is_object":true}]}"#.utf8))
    #expect(entries.count == 2)
    #expect(entries[1].isObject)
    let s = WUSPSnapshot(values: ["Device.WiFi.Radio.1.Channel": "36", "Device.WiFi.Radio.1.Name": "wlan0"])
    let merged = s.mergingAccess(entries)
    #expect(merged.isWritable("Device.WiFi.Radio.1.Channel"))
    #expect(!merged.isWritable("Device.WiFi.Radio.1.Name"))
    #expect(throws: ConsoleError.refused("no model")) { try WUSPRPC.decodeSupportedDM(Data(#"{"error":"no model"}"#.utf8)) }
}

@Test func snapshotKeepsAccessAndAppliesWrites() {
    var s = WUSPSnapshot.parse(#"[{"path":"Device.Time.Client.1.Servers","value":"a,b","access":"readWrite"},{"path":"Device.Time.Status","value":"Synchronized","access":"readOnly"},{"path":"Device.Firewall.Chain.1.Rule.2.Target","value":"Drop","access":"bogus"}]"#)
    #expect(s.isWritable("Device.Time.Client.1.Servers"))
    #expect(!s.isWritable("Device.Time.Status"))
    #expect(s.access["Device.Firewall.Chain.1.Rule.2.Target"] == nil)
    s.upsert([WUSPParam("Device.Time.Client.1.Servers", "c")])
    #expect(s["Device.Time.Client.1.Servers"] == "c")
    #expect(s.isWritable("Device.Time.Client.1.Servers"))
    s.remove(prefixes: ["Device.Firewall.Chain.1.Rule.2."])
    #expect(s["Device.Firewall.Chain.1.Rule.2.Target"] == nil)
}

@Test func deviceAPISendsWUSPCallsToTheRightMethods() async throws {
    let api = FakeAPI()
    api.replies["SendOperate"] = #"{"success":true}"#
    _ = try await api.wuspSet(peerID: "K", params: [WUSPParam("Device.Time.Enable", "true")])
    _ = try await api.wuspOperate(peerID: "K", command: "Device.Reboot()")
    _ = try await api.wuspDelete(peerID: "K", paths: ["Device.A.1."])
    #expect(api.calls.map(\.method) == ["SendSet", "SendOperate", "SendDelete"])
    let services = Set(api.calls.map(\.service))
    #expect(services == ["WUSPService"])
}

// MARK: - Settings derivations

private let settingsSnapshot = WUSPSnapshot(values: [
    "Device.Time.Client.1.Servers": "pool.ntp.org, time.apple.com", "Device.Time.Client.1.Enable": "true",
    "Device.Time.Status": "Synchronized",
    "Device.DHCPv4.Server.Pool.1.Enable": "true", "Device.DHCPv4.Server.Pool.1.LeaseTime": "86400",
    "Device.DHCPv4.Server.Pool.1.MinAddress": "192.168.1.100",
    "Device.WiFi.Radio.1.Name": "wlan0", "Device.WiFi.Radio.1.Channel": "36",
    "Device.WiFi.Radio.1.OperatingChannelBandwidth": "80MHz", "Device.WiFi.Radio.1.SupportedOperatingChannelBandwidths": "20MHz,40MHz",
    "Device.WiFi.Radio.1.PossibleChannels": "36,40,44,48,100-140",
    "Device.WiFi.SSID.1.SSID": "Home", "Device.WiFi.SSID.1.Enable": "true",
    "Device.WiFi.AccessPoint.2.SSIDReference": "Device.WiFi.SSID.1.",
    "Device.WiFi.AccessPoint.2.SSIDAdvertisementEnabled": "false",
    "Device.WiFi.AccessPoint.2.AssociatedDeviceNumberOfEntries": "3",
    "Device.Firewall.Chain.1.Name": "filter/INPUT", "Device.Firewall.Chain.1.Rule.2.Target": "Drop",
    "Device.Firewall.Chain.1.Rule.2.Protocol": "17", "Device.Firewall.Chain.1.Rule.2.SourceIP": "10.0.0.0",
    "Device.Firewall.Chain.1.Rule.2.SourceMask": "8", "Device.Firewall.Chain.1.Rule.1.Target": "Accept",
    "Device.WUSP_DNS.Supported": "true", "Device.WUSP_DNS.Mode": "Manual", "Device.WUSP_DNS.Servers": "1.1.1.1,9.9.9.9",
    "Device.WUSP_ExitNode.Supported": "true", "Device.WUSP_ExitNode.ClientSupported": "true",
    "Device.WUSP_ExitNode.CandidateNumberOfEntries": "2", "Device.WUSP_ExitNode.Candidate.1.IP": "100.64.0.2",
    "Device.WUSP_ExitNode.Candidate.1.Online": "true", "Device.WUSP_ExitNode.Candidate.2.Hostname": "no-ip",
    "Device.Cellular.Interface.1.Name": "wwan0", "Device.Cellular.Interface.1.Status": "Up",
    "Device.WUSP_CellularControl.Interface.1.ModemPath": "/org/freedesktop/ModemManager1/Modem/0",
    "Device.WUSP_CellularControl.Interface.1.SupportedOperations": "ApplyAPN, SendSMS,ListSMS",
    "Device.WUSP_CellularControl.Interface.1.SMSInboxJSON": #"{"messages":[{"index":"3","from":"+15550100","text":"Hi‮ there"}]}"#,
    "Device.Cellular.Interface.2.Name": "rmnet", "Device.WUSP_CellularControl.Interface.2.ModemPath": "rmnet_data1",
], access: [
    "Device.Time.Client.1.Servers": "readWrite", "Device.Time.Client.1.Enable": "readWrite",
    "Device.DHCPv4.Server.Pool.1.LeaseTime": "readWrite", "Device.WiFi.Radio.1.Channel": "readWrite",
    "Device.WiFi.SSID.1.SSID": "readWrite", "Device.WiFi.AccessPoint.2.SSIDAdvertisementEnabled": "writeOnly",
])

@Test func settingsDeriveLikeTheWeb() throws {
    let s = WUSPSettings.from(settingsSnapshot)
    let time = try #require(s.time)
    #expect(time.servers == ["pool.ntp.org", "time.apple.com"])
    #expect(time.serversWritable && time.enableWritable && time.enablePath == "Device.Time.Client.1.Enable")
    #expect(s.dhcpPools.first?.leaseWritable == true)
    #expect(s.dhcpPools.first?.enableWritable == false)
    let radio = try #require(s.radios.first)
    #expect(radio.canWrite("Channel") && !radio.canWrite("Enable"))
    #expect(radio.bandwidthOptions == ["80MHz", "20MHz", "40MHz"])
    #expect(radio.possibleChannels == ["36", "40", "44", "48"])
    let ssid = try #require(s.ssids.first)
    #expect(ssid.broadcastPath == "Device.WiFi.AccessPoint.2.SSIDAdvertisementEnabled")
    #expect(ssid.broadcast == false && ssid.broadcastWritable && ssid.ssidWritable && ssid.stations == 3)
    let chain = try #require(s.firewall.first)
    #expect(chain.rules.map(\.index) == [1, 2])
    #expect(chain.rules[1].source == "10.0.0.0/8")
    #expect(WUSPSettings.protocolLabel(chain.rules[1].proto) == "UDP")
    #expect(chain.addPath == "Device.Firewall.Chain.1.Rule.")
    #expect(s.agentDNS?.manual == true && s.agentDNS?.servers == ["1.1.1.1", "9.9.9.9"])
    #expect(s.exitNode?.candidates.map(\.ip) == ["100.64.0.2"])
    #expect(s.cellular.map(\.id) == [1])
    let modem = try #require(s.cellular.first)
    #expect(modem.supports("ApplyAPN") && modem.supportsSMS && !modem.supports("SwitchSIM"))
    #expect(modem.command("SendSMS") == "Device.WUSP_CellularControl.Interface.1.SendSMS()")
    #expect(modem.sms.first?.sender == "+15550100")
    #expect(modem.sms.first?.body == "Hi there")
    #expect(WUSPSettings.isIPAddress("2606:4700::1111") && !WUSPSettings.isIPAddress("dns.google"))
}

@Test func managementTabsFollowData() {
    let data = DeviceData.from(settingsSnapshot)
    let tabs = DeviceTabCatalog.tabs(data, stale: false, management: true)
    #expect(tabs.contains(.settings) && tabs.contains(.dataModel) && tabs.contains(.backups))
    #expect(!tabs.contains(.routeros))
    #expect(!DeviceTabCatalog.tabs(data, stale: false).contains(.settings))
    let none = DeviceTabCatalog.tabs(DeviceData(), stale: false, management: true, routerOS: true)
    #expect(none == [.overview, .routeros, .links, .backups, .information, .tools])
}

@Test func dataModelGroupsAndFilters() {
    let groups = DataModelBrowser.groups(settingsSnapshot, filter: .writable)
    #expect(groups.map(\.name) == ["DHCPv4", "Time", "WiFi"])
    let allWritable = groups.flatMap(\.rows).allSatisfy(\.writable)
    #expect(allWritable)
    let hits = DataModelBrowser.groups(settingsSnapshot, search: "home")
    #expect(hits.flatMap(\.rows).map(\.path) == ["Device.WiFi.SSID.1.SSID"])
    #expect(DataModelBrowser.totals(settingsSnapshot).writable == 6)
}

// MARK: - Backups

@Test func backupRequestsAndReplies() throws {
    let list = try json(DeviceBackupRPC.listRequest(peerID: "p1", publicKey: "KEY=", name: "lux-hex"))
    #expect(list["source_peer_ids"] as? [String] == ["p1", "KEY="])
    #expect(list["source_peer_name"] as? String == "lux-hex")
    let create = try json(DeviceBackupRPC.createRequest(peerID: "p1", name: "Before upgrade"))
    #expect(create["protocol"] as? String == "wusp" && create["peer_id"] as? String == "p1")
    let apply = try json(DeviceBackupRPC.provisionRequest(peerID: "p1", snapshotID: "s9"))
    #expect(apply["snapshot_id"] as? String == "s9")

    let snap = Data(#"[{"path":"Device.DeviceInfo.ModelName","value":"x"}]"#.utf8).base64EncodedString()
    let rows = try DeviceBackupRPC.decodeList(Data(#"{"snapshots":[{"id":"a","name":"old","created_at":"100"},{"id":"b","name":"new","created_at":"200","has_backup":true,"backup_size":4096,"device_snapshot":"\#(snap)"}]}"#.utf8))
    #expect(rows.map(\.id) == ["b", "a"])
    #expect(rows[0].hasExport && rows[0].exportSize == 4096 && rows[0].fieldCount == 1)
    let wrapped = try DeviceBackupRPC.decodeList(Data(#"{"data":{"snapshots":[{"id":"c"}]}}"#.utf8))
    #expect(wrapped.map(\.id) == ["c"])
    #expect(throws: ConsoleError.refused("quota")) { try DeviceBackupRPC.decodeOne(Data(#"{"success":false,"error":"quota"}"#.utf8), fallback: "x") }
    #expect(throws: ConsoleError.refused("Delete failed")) { try DeviceBackupRPC.decodeAck(Data("{}".utf8), fallback: "Delete failed") }
}

// MARK: - RouterOS

@Test func routerOSResourceEnumMatchesTheHub() {
    #expect(RouterOSResource.allCases.count == 24)
    #expect(RouterOSResource.addresses.rawValue == 1 && RouterOSResource.health.rawValue == 24)
    #expect(RouterOSResource(wire: "ROUTEROS_RESOURCE_IP_ADDRESSES") == .addresses)
    #expect(RouterOSResource(wire: "ROUTEROS_RESOURCE_TR069_CLIENT") == .tr069)
    #expect(RouterOSResource(wire: 9 as NSNumber) == .interfaces)
    #expect(RouterOSResource(wire: "ROUTEROS_RESOURCE_UNKNOWN") == nil)
    #expect(Set(RouterOSResource.menuOrder) == Set(RouterOSResource.allCases))
}

@Test func routerOSRequestsUseNumericResourceAndSnakeCase() throws {
    let list = try json(RouterOSRPC.listRequest(peerID: "p1", resource: .firewall))
    #expect(list["resource"] as? Int == 3 && list["cached_only"] as? Bool == false && list["peer_id"] as? String == "p1")
    let update = try json(RouterOSRPC.mutateRequest(peerID: "p1", resource: .addresses, id: "*3", fields: ["comment": "lan"]))
    #expect(update["id"] as? String == "*3" && (update["fields"] as? [String: String]) == ["comment": "lan"])
    let del = try json(RouterOSRPC.deleteRequest(peerID: "p1", resource: .routes, id: "*A"))
    #expect(del["resource"] as? Int == 2 && del["id"] as? String == "*A")
    let saved = try json(RouterOSRPC.configureAccessRequest(peerID: "p1", username: "admin", password: "pw", port: nil,
                                                            useTLS: true, useSavedWinbox: true))
    #expect(saved["username"] as? String == "" && saved["password"] as? String == "" && saved["port"] as? Int == 0)
    #expect(saved["use_saved_winbox"] as? Bool == true && saved["use_tls"] as? Bool == true)
}

@Test func routerOSRepliesDecode() throws {
    let (overview, error) = try RouterOSRPC.decodeOverview(Data(#"{"success":true,"capability":{"api_ready":true,"api_port":8729,"api_tls":true,"last_validated":"2026-12-05T10:00:00Z","preferred_username":"admin"},"identity":{"identity":"lux-hex","version":"7.16","board_name":"hAP ax3"},"system_resource":{"cpu-load":"3","uptime":"1w2d"},"routerboard":{"serial-number":"HE0"}}"#.utf8))
    #expect(error == nil)
    #expect(overview.capability.apiReady && overview.capability.apiPort == 8729 && overview.capability.apiTLS)
    #expect(overview.capability.lastValidated == Date(timeIntervalSince1970: 1_796_464_800))
    #expect(overview.identity.identity == "lux-hex" && overview.identity.boardName == "hAP ax3")
    #expect(overview.systemResource["cpu-load"] == "3" && overview.routerboard["serial-number"] == "HE0")

    // No saved access: a state, not an error.
    let (locked, lockedError) = try RouterOSRPC.decodeOverview(Data(#"{"capability":{"candidate":true,"has_saved_winbox":true,"last_validated":{"seconds":"1796464800"}}}"#.utf8))
    #expect(lockedError == nil && !locked.capability.apiReady && locked.capability.hasSavedWinbox)
    #expect(locked.capability.lastValidated == Date(timeIntervalSince1970: 1_796_464_800))

    let table = try RouterOSRPC.decodeList(Data(#"{"success":true,"records":[{"id":"*1","fields":{"address":"192.168.88.1/24","interface":"bridge","__dynamic":"false"}},{"fields":{"address":"10.0.0.1/24"}}],"observed_at":"2026-12-05T10:00:00Z","cached":true}"#.utf8))
    #expect(table.records.map(\.id) == ["*1", "#1"])
    #expect(table.cached && table.observedAt != nil)
    #expect(RouterOSRPC.columns(table.records) == ["address", "interface"])
    #expect(table.records[0].visibleFields.map(\.key) == ["address", "interface"])
    #expect(table.records[0].matches("BRIDGE") && !table.records[0].matches("ether9"))
    #expect(throws: ConsoleError.refused("not logged in")) { try RouterOSRPC.decodeList(Data(#"{"success":false,"error":"not logged in"}"#.utf8)) }
    #expect(throws: ConsoleError.refused("Add failed")) { try RouterOSRPC.decodeMutation(Data("{}".utf8), fallback: "Add failed") }
    #expect(try RouterOSRPC.decodeConfigureAccess(Data(#"{"success":true,"capability":{"api_ready":true}}"#.utf8)).apiReady)
}

@Test func routerOSEditorSendsOnlyChanges() {
    let record = RouterOSRecord(id: "*1", fields: ["address": "192.168.88.1/24", "interface": "bridge", "__x": "1"])
    var rows = RouterOSEditor.rows(for: record)
    #expect(rows.map(\.key) == ["address", "interface"])
    #expect(RouterOSEditor.fields(rows, original: record) == .failure(.noChanges))
    rows[1].value = "ether2"
    rows.append(.init(key: " comment ", value: "uplink"))
    #expect(RouterOSEditor.fields(rows, original: record) == .success(["interface": "ether2", "comment": "uplink"]))
    #expect(RouterOSEditor.fields([.init()], original: nil) == .failure(.noFields))
    #expect(RouterOSEditor.rows(for: nil).count == 1)
}

@MainActor
@Test func routerOSWorkspaceLoadsOnOpenAndReloadsAfterAChange() async {
    let api = FakeAPI()
    api.replies["GetOverview"] = #"{"success":true,"capability":{"api_ready":true}}"#
    api.replies["ListResource"] = #"{"success":true,"records":[{"id":"*1","fields":{"name":"ether1"}}]}"#
    let model = RouterOSWorkspaceModel(peerID: "p1", api: api)
    await model.open()
    #expect(model.accessReady && model.count(.interfaces) == 1)
    await model.choose(.interfaces)
    #expect(api.calls.map(\.method) == ["GetOverview", "ListResource"])
    #expect(await model.delete(id: "*1"))
    #expect(model.notice == .deleted)
    #expect(api.calls.map(\.method).suffix(2) == ["DeleteResource", "ListResource"])
    let services = Set(api.calls.map(\.service))
    #expect(services == ["RouterOSService"])

    api.replies["UpdateResource"] = #"{"success":false,"error":"failure: bad value"}"#
    #expect(await model.update(id: "*1", fields: ["mtu": "x"]) == false)
    #expect(model.error == "failure: bad value")
}

@MainActor
@Test func routerOSWorkspaceWithoutAccessLoadsNoTable() async {
    let api = FakeAPI()
    api.replies["GetOverview"] = #"{"capability":{"candidate":true}}"#
    let model = RouterOSWorkspaceModel(peerID: "p1", api: api)
    await model.open()
    await model.choose(.routes)
    #expect(!model.accessReady && model.error == nil)
    #expect(api.calls.map(\.method) == ["GetOverview"])
}

// MARK: - Write flow

@MainActor
@Test func supportedModelAccessSurvivesARefresh() async {
    let api = FakeAPI()
    api.state = WUSPDeviceState(peerID: "K", snapshot: WUSPSnapshot(values: ["Device.Time.Client.1.Servers": "a"]))
    api.replies["GetSupportedDM"] = #"{"success":true,"entries":[{"path":"Device.Time.Client.{i}.Servers","access":"readWrite"}]}"#
    let page = DevicePageModel(publicKey: "K", api: api, cache: DeviceStateCache())
    await page.load()
    #expect(page.data?.settings.time?.serversWritable == false)
    await page.loadAccessIfNeeded()
    #expect(page.data?.settings.time?.serversWritable == true)
    await page.refresh()
    #expect(page.data?.settings.time?.serversWritable == true)
    // Read once, not again on the next tab.
    await page.loadAccessIfNeeded()
    #expect(api.calls.filter { $0.method == "GetSupportedDM" }.count == 1)
}

@MainActor
@Test func pendingWriteSettlesFromTheDevice() async {
    let api = FakeAPI()
    api.state = WUSPDeviceState(peerID: "K", snapshot: WUSPSnapshot(values: ["Device.Time.Enable": "false"],
                                                                   access: ["Device.Time.Enable": "readWrite"]))
    api.replies["SendSet"] = #"{"success":false,"result":{"state":"pending"}}"#
    api.replies["SendGet"] = #"{"success":true,"params":[{"path":"Device.Time.Enable","value":"1"}]}"#
    let page = DevicePageModel(publicKey: "K", api: api, cache: DeviceStateCache())
    page.confirmDelays = [.zero]
    await page.load()
    #expect(await page.set([WUSPParam("Device.Time.Enable", "true")], key: "Device.Time.Enable") == .pending)
    #expect(page.writeNotice == "pending")
    await page.confirmTask?.value
    #expect(page.writeNotice == "saved" && page.writeError == nil)
    #expect(page.snapshot["Device.Time.Enable"] == "1")

    // The device kept its old value: show it and say so on that row.
    api.replies["SendGet"] = #"{"success":true,"params":[{"path":"Device.Time.Enable","value":"false"}]}"#
    _ = await page.set([WUSPParam("Device.Time.Enable", "true")], key: "Device.Time.Enable")
    await page.confirmTask?.value
    #expect(page.writeError == "notKept" && page.failedKey == "Device.Time.Enable")
    #expect(page.snapshot["Device.Time.Enable"] == "false")
}

@MainActor
@Test func failedWriteMarksItsRow() async {
    let api = FakeAPI()
    api.state = WUSPDeviceState(peerID: "K", snapshot: WUSPSnapshot(values: ["Device.A.B": "1"]))
    api.replies["SendSet"] = #"{"success":false,"error":"Read-only parameter"}"#
    let page = DevicePageModel(publicKey: "K", api: api, cache: DeviceStateCache())
    await page.load()
    #expect(await page.set([WUSPParam("Device.A.B", "2")], key: "Device.A.B") == .failed("Read-only parameter"))
    #expect(page.failedKey == "Device.A.B" && page.snapshot["Device.A.B"] == "1")
    page.clearWriteStatus()
    #expect(page.failedKey == nil)
}

@Test func backupsFilterToTheDeviceAndGateRestore() throws {
    let rows = try DeviceBackupRPC.decodeList(Data(#"{"snapshots":[{"id":"1","peer_id":"p1","protocol":"wusp"},{"id":"2","peer_id":"other"},{"id":"3","name":"Lux-Hex "},{"id":"4","name":"x"},{"id":"5","peer_id":"KEY=","protocol":"mikrotik","has_backup":true}]}"#.utf8))
    let mine = DeviceBackupRPC.forDevice(rows, peerID: "p1", publicKey: "KEY=", name: "lux-hex")
    #expect(Set(mine.map(\.id)) == ["1", "3", "5"])
    let restorable = mine.filter(\.canRestore)
    #expect(restorable.isEmpty)
    let snap = Data(#"[{"path":"Device.X.Y","value":"1"}]"#.utf8).base64EncodedString()
    let wusp = try DeviceBackupRPC.decodeList(Data(#"{"snapshots":[{"id":"9","device_snapshot":"\#(snap)"}]}"#.utf8))
    #expect(wusp.first?.canRestore == true)
}

// MARK: - History

private func uvarint(_ v: UInt64) -> [UInt8] {
    var v = v
    var out: [UInt8] = []
    while v >= 0x80 { out.append(UInt8(v & 0x7f) | 0x80); v >>= 7 }
    out.append(UInt8(v))
    return out
}

private func zigzag(_ v: Int64) -> [UInt8] { uvarint(UInt64(bitPattern: (v << 1) ^ (v >> 63))) }

/// Two samples a minute apart; station count 3 then 5, noise -95 in the second only.
private let historyPayload: [UInt8] = uvarint(2) + uvarint(2) + [2, 11] + uvarint(1_796_464_800) + uvarint(60)
    + [0b10] + zigzag(-95)
    + [0b11] + zigzag(3) + zigzag(2)

private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

@Test func wifiHistoryDecodesPlainAndDeflatedBlocks() throws {
    let plain = try #require(WiFiHistory.decodeHex(hex([0x57, 0x48, 1, 0] + historyPayload)))
    #expect(plain.samples.count == 2)
    #expect(plain.series(.stationCount).map(\.value) == [3, 5])
    #expect(plain.series(.noise).map(\.value) == [-95])
    #expect(plain.samples[1].time == Date(timeIntervalSince1970: 1_796_464_860))

    var deflated = [UInt8](repeating: 0, count: 256)
    let n = historyPayload.withUnsafeBufferPointer { src in
        deflated.withUnsafeMutableBufferPointer { dst in
            compression_encode_buffer(dst.baseAddress!, dst.count, src.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
        }
    }
    #expect(n > 0)
    let packed = try #require(WiFiHistory.decodeHex(hex([0x57, 0x48, 1, 1] + Array(deflated[0..<n]))))
    #expect(packed == plain)

    #expect(WiFiHistory.decodeHex("") == WiFiHistory(samples: []))
    #expect(WiFiHistory.decodeHex("zz") == nil)
    #expect(WiFiHistory.decodeHex(hex([0x57, 0x48, 2, 0] + historyPayload)) == nil)
    #expect(WiFiHistory.decodeHex(hex([0x57, 0x48, 1, 0] + historyPayload + [0])) == nil)

    let rows = WiFiHistoryRows.from(WUSPSnapshot(values: [
        "Device.WUSP_WiFiTelemetry.Radio.1.Interface": "wlan0", "Device.WUSP_WiFiTelemetry.Radio.1.Channel": "36",
        "Device.WUSP_WiFiTelemetry.Radio.1.History": hex([0x57, 0x48, 1, 0] + historyPayload),
        "Device.WUSP_WiFiTelemetry.Station.1.MACAddress": "AA:BB:CC:00:11:22",
        "Device.WUSP_WiFiTelemetry.Station.1.History": "",
    ]))
    #expect(rows.radios.map(\.name) == ["wlan0 · ch 36"])
    #expect(rows.stations.isEmpty)
}

@Test func cellularTowerHistoryDecodes() throws {
    let body = try json(CellularTowerRPC.request(peerID: "KEY="))
    #expect(body["peer_id"] as? String == "KEY=")
    let view = try #require(try CellularTowerRPC.decode(Data(#"{"tower":{"rat":"LTE","band":"B3","pci":101,"cell_id":"123456","rsrp":-98,"collected_at":"2026-12-05T10:00:00Z","history":[{"time":"1796464860","rsrp":-97,"sinr":12,"pci":101,"cell_id":"123456"},{"time":"1796464800","rsrp":-99}]}}"#.utf8)))
    #expect(view.rat == "LTE" && view.pci == 101 && view.cellID == "123456" && view.rsrp == -98)
    #expect(view.history.map(\.rsrp) == [-99, -97])
    #expect(view.history[1].sinr == 12 && view.history[0].sinr == nil)
    #expect(try CellularTowerRPC.decode(Data("{}".utf8)) == nil)
}
