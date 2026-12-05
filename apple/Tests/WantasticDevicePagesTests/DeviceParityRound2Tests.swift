import Foundation
import Testing
@testable import WantasticDevicePages
import WantasticConsoleAPI
import WantasticKit

// Round 2 of DEVICE_PARITY.md: the fiber OLT/ONU models and the control
// schema, wireless links, the cell tower, EasyMesh, the read-only
// WantasticMesh view, OS accounts, per-client Wi-Fi metrics, the data
// model's live/objects filters and the backup download ticket. Rules are
// the web's lib/*.ts, case for case.

private func snapshot(_ values: [String: String], access: [String: String] = [:]) -> WUSPSnapshot {
    WUSPSnapshot(values: values, access: access)
}

private func json(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

// MARK: - OLT

private let oltValues: [String: String] = [
    "Device.WUSP_OLT.Installed": "true",
    "Device.WUSP_OLT.Status": "ok",
    "Device.WUSP_OLT.Temperature": "48",
    "Device.WUSP_OLT.TemperatureAlarmHigh": "55",
    "Device.WUSP_OLT.CpuPercent": "91",
    "Device.WUSP_OLT.AutoSave": "false",
    "Device.WUSP_OLT.SupportedOperations": "ONU.Reboot, ONU.Disable",
    "Device.WUSP_OLT.PONPort.1.Name": "pon1",
    "Device.WUSP_OLT.PONPort.1.Type": "pon",
    "Device.WUSP_OLT.PONPort.1.Status": "up",
    "Device.WUSP_OLT.PONPort.2.Name": "ge1",
    "Device.WUSP_OLT.PONPort.2.Type": "ge",
    "Device.WUSP_OLT.PONPort.2.Speed": "1000",
    "Device.WUSP_OLT.ONU.Index": "command input, not a row",
    "Device.WUSP_OLT.ONU.1.Index": "0/1/1",
    "Device.WUSP_OLT.ONU.1.PONPort": "pon1",
    "Device.WUSP_OLT.ONU.1.SerialNumber": "SAME0001",
    "Device.WUSP_OLT.ONU.1.Status": "online",
    "Device.WUSP_OLT.ONU.1.RxPower": "-25.5",
    "Device.WUSP_OLT.ONU.1.LastDownCause": "--",
    "Device.WUSP_OLT.ONU.2.Index": "0/1/2",
    "Device.WUSP_OLT.ONU.2.PONPort": "pon1",
    "Device.WUSP_OLT.ONU.2.SerialNumber": "SAME0001",
    "Device.WUSP_OLT.ONU.2.Status": "offline",
    "Device.WUSP_OLT.ONU.3.Index": "0/1/3",
    "Device.WUSP_OLT.ONU.3.PONPort": "pon1",
    "Device.WUSP_OLT.ONU.3.Status": "online",
    "Device.WUSP_OLT.ONU.3.RxPower": "-28",
    "Device.WUSP_OLT.ProvisionedONU.4.OnuID": "0/1/1",
    "Device.WUSP_OLT.ProvisionedONU.4.LineID": "10",
    "Device.WUSP_OLT.ProvisionedONU.4.Desc": "Shop",
    "Device.WUSP_OLT.LineProfile.1.ID": "10",
    "Device.WUSP_OLT.LineProfile.1.Name": "100M",
]

@Test func oltParsesRowsByInstanceNotSerial() throws {
    let olt = try #require(OLTOverview.from(snapshot(oltValues)))
    #expect(olt.live)
    #expect(olt.ponPorts.map(\.name) == ["pon1"])
    #expect(olt.uplinks.map(\.name) == ["ge1"])
    // Two ONUs report the same serial: still two rows, by instance.
    #expect(olt.onus.map(\.index) == [1, 2, 3])
    #expect(olt.onus.filter { $0.serial == "SAME0001" }.count == 2)
    #expect(olt.onus[0].lastDownCause == "")
    #expect(olt.totalONUs == 3 && olt.onlineONUs == 2)
    let a = olt.attention
    #expect(a.offline == 1 && a.weak == 1 && a.critical == 1)
    #expect(olt.provisioning(olt.onus[0])?.desc == "Shop")
    #expect(olt.provisioning(olt.onus[0])?.prefix == "Device.WUSP_OLT.ProvisionedONU.4.")
    #expect(olt.autoSave == false)
    #expect(OLTOptics.temperatureTone(olt.temperatureC, high: olt.alarmHighC) == .warn)
    #expect(OLTOptics.loadTone(olt.cpuPercent) == .bad)
    #expect(olt.onus(search: "shop").map(\.index) == [1])
}

@Test func oltOptics() {
    #expect(OLTOptics.grade(nil) == .unknown)
    #expect(OLTOptics.grade(-7) == .overload)
    #expect(OLTOptics.grade(-24) == .good)
    #expect(OLTOptics.grade(-26.9) == .low)
    #expect(OLTOptics.grade(-27.1) == .critical)
    #expect(OLTOptics.scale(-30) == 0 && OLTOptics.scale(-5) == 1)
    #expect(OLTOptics.distance(1250) == "1.25 km")
    #expect(OLTOptics.speed(1000) == "1 Gbps")
}

@Test func oltOffersFollowsTheWeb() throws {
    var olt = try #require(OLTOverview.from(snapshot(oltValues)))
    #expect(olt.offers("ONU.Reboot"))
    #expect(!olt.offers("SaveConfig"))
    #expect(olt.canRun("ONU.Disable") && !olt.canRun("ONU.Reset"))
    olt.operations = []
    #expect(olt.offers("SaveConfig"))
    olt.operations = ["X"]
    olt.controlSchemaVersion = "7"
    #expect(olt.offers("SaveConfig"))
    let schema = OLTControlSchema.parse(#"{"format":"wusp-olt-controls/1","operations":[{"path":"Device.WUSP_OLT.SaveConfig()","supported":false}]}"#)
    #expect(!olt.offers("SaveConfig", schema: schema))
    #expect(OLTONUAction.disable.command == "Device.WUSP_OLT.ONU.Disable()")
    #expect(OLTONUAction.reboot.inputs(olt.onus[0]) == [WUSPParam("Device.WUSP_OLT.ONU.Index", "0/1/1")])
}

private let schemaJSON = """
{"format":"wusp-olt-controls/1","version":"7","root":"Device.WUSP_OLT.",
 "params":[
  {"path":"Device.WUSP_OLT.System.Name","name":"Name","label":"System name","type":"string","access":"readWrite","settable":true,"effect":"config","group":"System","page":"Basic","maxLength":8},
  {"path":"Device.WUSP_OLT.System.Mode","name":"Mode","type":"string","access":"readWrite","settable":true,"effect":"disruptive","group":"System","page":"Basic","enum":["a","b"]},
  {"path":"Device.WUSP_OLT.Switching.VLAN.List.{i}.VID","table":"Device.WUSP_OLT.Switching.VLAN.List.{i}.","name":"VID","type":"int","access":"readOnly","group":"Switching","page":"VLAN"}
 ],
 "tables":[{"path":"Device.WUSP_OLT.Switching.VLAN.List.{i}.","label":"VLANs","group":"Switching","page":"VLAN","key":"VID","addable":true,"deletable":true,
            "addCommand":"Switching.VLAN.Add()","deleteCommand":"Switching.VLAN.Delete()","addArgs":[{"name":"VID","type":"int","required":true,"min":1,"max":4094}]}],
 "operations":[
  {"path":"Device.WUSP_OLT.Reboot()","label":"Restart","effect":"destructive","confirm":true,"group":"System","page":"Basic","supported":true},
  {"path":"Device.WUSP_OLT.Hidden()","group":"System","supported":true},
  {"path":"Device.WUSP_OLT.Switching.VLAN.Add()","group":"Switching","supported":true,"inputs":[{"name":"VID","type":"int","required":true,"min":1,"max":4094}]},
  {"path":"Device.WUSP_OLT.Off()","group":"System","page":"Basic","supported":false}
 ]}
"""

@Test func oltControlSchemaGroupsLikeTheWeb() throws {
    var values = oltValues
    values["Device.WUSP_OLT.ControlSchemaVersion"] = "7"
    values["Device.WUSP_OLT.ControlSchema"] = schemaJSON
    values["Device.WUSP_OLT.System.Name"] = "olt-a"
    values["Device.WUSP_OLT.System.Mode"] = "a"
    values["Device.WUSP_OLT.Switching.VLAN.List.1.VID"] = "100"
    values["Device.WUSP_OLT.Switching.VLAN.List.2.VID"] = "200"
    values["Device.WUSP_OLT.Management.Time.Zone"] = "UTC"
    values["Device.WUSP_OLT.PageCache.Blob"] = "x"
    let olt = try #require(OLTOverview.from(snapshot(values)))
    let schema = try #require(OLTControlSchema.inline(olt))
    #expect(schema.params.count == 3 && schema.tables.count == 1)
    let groups = OLTControls.groups(schema: schema, values: olt.values)
    let system = try #require(groups.first { $0.name == "System" })
    let basic = try #require(system.sections.first { $0.page == "Basic" })
    #expect(basic.fields.map(\.path) == ["Device.WUSP_OLT.System.Name", "Device.WUSP_OLT.System.Mode"])
    // Only supported commands with a page.
    #expect(basic.commands.map(\.path) == ["Device.WUSP_OLT.Reboot()"])
    #expect(basic.commands[0].destructive)
    let vlan = try #require(groups.first { $0.name == "Switching" }?.sections.first)
    #expect(vlan.tables.first?.rows.map(\.instance) == [1, 2])
    // Unmodelled values are listed read-only; internal and curated roots never.
    let management = try #require(groups.first { $0.name == "Management" })
    #expect(management.sections.first?.raw.map(\.path) == ["Device.WUSP_OLT.Management.Time.Zone"])
    #expect(!groups.contains { $0.name == "PageCache" || $0.name == "ONU" || $0.name == "PONPort" })
    // Settings cards scope by prefix.
    let vlanCard = OLTControls.groups(schema: schema, values: olt.values, prefixes: OLTSettingsCard.vlans.prefixes)
    #expect(vlanCard.map(\.name) == ["Switching"])
    // Limits.
    let name = basic.fields[0]
    #expect(OLTControls.problem(name, "toolongname") == "length")
    #expect(OLTControls.problem(name, "short") == nil)
    #expect(OLTControls.problem(basic.fields[1], "c") == "choice")
    let add = try #require(schema.operations.first { $0.path.hasSuffix("VLAN.Add()") }?.inputs?.first)
    #expect(OLTControls.problem(add, "") == "required")
    #expect(OLTControls.problem(add, "5000") == "range")
    #expect(OLTControls.problem(add, "1.5") == "number")
    #expect(OLTControls.problem(add, "100") == nil)
    let cmd = OLTControlSchema.Command.bare("Device.WUSP_OLT.Switching.VLAN.Add()", inputs: [add])
    #expect(OLTControls.inputs(cmd, ["VID": " 300 "]) == [WUSPParam("Device.WUSP_OLT.Switching.VLAN.Add.VID", "300")])
    #expect(OLTControlSchema.parse(#"{"format":"other","params":[]}"#) == nil)
}

@Test func oltWithoutSchemaListsValuesReadOnly() throws {
    var values = oltValues
    values["Device.WUSP_OLT.System.Info.Power1"] = "ok"
    let olt = try #require(OLTOverview.from(snapshot(values)))
    #expect(OLTControlSchema.inline(olt) == nil)
    let groups = OLTControls.groups(schema: nil, values: olt.values)
    #expect(groups.flatMap(\.sections).allSatisfy { $0.fields.isEmpty && $0.commands.isEmpty })
    #expect(groups.flatMap(\.sections).flatMap(\.raw).map(\.path) == ["Device.WUSP_OLT.System.Info.Power1"])
}

// MARK: - ONU

private let onuValues: [String: String] = [
    "Device.WUSP_ONU.Status": "ok",
    "Device.WUSP_ONU.LinkStatus": "up",
    "Device.WUSP_ONU.RxPower": "-19.2",
    "Device.WUSP_ONU.SerialNumber": "ZTEG1234",
    "Device.WUSP_ONU.SupportedOperations": "Reboot,FactoryRestore,Network.WLAN.KickStation",
    "Device.WUSP_ONU.Network.Radio.1.Band": "2.4GHz",
    "Device.WUSP_ONU.Network.Radio.1.Enable": "true",
    "Device.WUSP_ONU.Network.Radio.1.Channel": "6",
    "Device.WUSP_ONU.Network.Radio.1.Writable": "Enable,Channel",
    "Device.WUSP_ONU.Network.Radio.1.SSIDWritable": "Name,Passphrase",
    "Device.WUSP_ONU.Network.SSID.1.Name": "Home",
    "Device.WUSP_ONU.Network.SSID.1.Radio": "1",
    "Device.WUSP_ONU.Network.SSID.1.Interface": "wlan0",
    "Device.WUSP_ONU.Network.SSID.1.AuthMode": "WPA2PSK",
    "Device.WUSP_ONU.Network.Route.Destination": "command input",
    "Device.WUSP_ONU.Network.Route.1.Destination": "10.0.0.0",
    "Device.WUSP_ONU.Network.Route.1.Gateway": "192.168.1.1",
    "Device.WUSP_ONU.Network.Firewall.Rule.1.Table": "",
    "Device.WUSP_ONU.Network.Firewall.Rule.1.Chain": "INPUT",
    "Device.WUSP_ONU.Network.Firewall.Rule.1.Type": "rule",
    "Device.WUSP_ONU.Network.Firewall.Rule.1.Raw": "-A INPUT -p tcp --dport 23 -j DROP",
    "Device.WUSP_ONU.Network.Firewall.Rule.2.Type": "policy",
    "Device.WUSP_ONU.Network.Firewall.Rule.2.Raw": "-P INPUT ACCEPT",
    "Device.WUSP_ONU.Network.WAN.1.Name": "INTERNET",
    "Device.WUSP_ONU.Network.WAN.1.VLANID": "35",
]

@Test func onuParsesAndWritesLikeTheWeb() throws {
    let onu = try #require(ONUOverview.from(snapshot(onuValues)))
    #expect(onu.live && onu.linkUp == true && onu.hasNetwork)
    #expect(onu.identity.first?.1 == "ZTEG1234")
    #expect(onu.routes.map(\.index) == [1])
    #expect(onu.offers("Reboot") && !onu.offers("RestoreConfig"))
    let radio = try #require(onu.radios.first)
    var draft = ONUWrites.RadioDraft()
    draft.channel = "11"
    draft.bandwidth = "40MHz" // not writable: ignored
    var ssid = ONUWrites.SSIDDraft()
    ssid.name = "Shop"
    ssid.passphrase = "short"
    draft.ssids[1] = ssid
    let change = ONUWrites.wifi(radio, onu.ssids(of: radio), draft)
    #expect(change.inputs == [
        WUSPParam("Device.WUSP_ONU.Network.Radio.1.Channel", "11"),
        WUSPParam("Device.WUSP_ONU.Network.SSID.1.Interface", "wlan0"),
        WUSPParam("Device.WUSP_ONU.Network.SSID.1.Name", "Shop"),
        WUSPParam("Device.WUSP_ONU.Network.SSID.1.Passphrase", "short"),
    ])
    #expect(change.problem == "passphrase")
    #expect(ONUWrites.firewallDeleteArgs(onu.firewall[0]) == "-t filter -D INPUT -p tcp --dport 23 -j DROP")
    #expect(ONUWrites.firewallDeleteArgs(onu.firewall[1]) == nil)
    #expect(ONUWrites.routeAddInputs(destination: "10.1.0.0/16", gateway: " ", iface: "br0")
            == [WUSPParam("Device.WUSP_ONU.Network.Route.Destination", "10.1.0.0/16"), WUSPParam("Device.WUSP_ONU.Network.Route.Interface", "br0")])
    #expect(ONUWrites.wan(onu.wan[0], vlanMode: nil, vlanID: "35", mode: "bridge") == [WUSPParam("Device.WUSP_ONU.Network.WAN.1.Mode", "bridge")])
    // An OLT snapshot is never shown as an ONU.
    let both = DeviceData.from(snapshot(oltValues.merging(onuValues) { a, _ in a }))
    #expect(both.olt != nil && both.onu == nil)
}

// MARK: - Links

@Test func linksDecodeAndAntennaRequest() throws {
    let reply = """
    {"links":[{"id":"l1","confidence":"confirmed","ssid":"bh","frequency_mhz":5800,"width_mhz":40,
      "distance":{"known":true,"meters":2350},"latency":{"known":true,"avg_us":1800,"loss_permille":5},
      "to_remote":{"phy_rate_bps":300000000,"has_airtime":true,"airtime_permille":250,"modulation":{"nx":8,"name":"256QAM","nss":2}},
      "local":{"peer_id":"A","name":"ap","managed":true,"rf":{"has_signal":true,"signal_dbm":-58,"chain_dbm":[-57,-60]},
               "antenna":{"has_antenna_gain":true,"antenna_gain_dbi":23}},
      "remote":{"name":"sta","rf":{"has_signal":false,"signal_dbm":-99}}}]}
    """
    let links = try WirelessLinksRPC.decode(Data(reply.utf8))
    let l = try #require(links.first)
    #expect(l.distanceM == 2350 && l.latencyAvgUs == 1800)
    #expect(l.local.signalDbm == -58 && l.local.chains == [-57, -60])
    #expect(l.remote.signalDbm == nil)
    #expect(l.local.antenna?.gainDbi == 23 && l.local.antenna?.heightM == nil)
    #expect(l.toRemote.airtimePercent == 25)
    #expect(l.toRemote.modulation?.label == "8x (256QAM MIMO)")
    #expect(WirelessLinksRPC.rate(300_000_000) == "300.00 Mbps")
    let body = try json(WirelessLinksRPC.antennaRequest(deviceID: "dev", LinkAntennaInput(gainDbi: 23, heightM: nil, txPowerDbm: 20)))
    let a = try #require(body["antenna"] as? [String: Any])
    #expect(a["has_antenna_gain"] as? Bool == true && a["has_antenna_height"] as? Bool == false && a["tx_power_dbm"] as? Double == 20)
    let clear = try json(WirelessLinksRPC.antennaRequest(deviceID: "dev", nil))
    #expect(clear["clear"] as? Bool == true)
}

// MARK: - Cell tower

@Test func towerCardDecodesAndEstimatesNeighbours() throws {
    let reply = """
    {"tower":{"rat":"LTE","band":"B3","pci":101,"earfcn":1300,"rsrp":-90,"operator":"Op","mcc":604,"mnc":0,
      "carriers":[{"role":"PCC","rat":"LTE","band":"B3","earfcn":1300,"pci":101,"rsrp":-90}],
      "neighbors":[{"rat":"LTE","frequency":1300,"pci":202,"rsrp":-100},{"rat":"LTE","frequency":1850,"pci":303,"rsrp":-95}],
      "tower_known":true,"tower_latitude":33.5,"tower_longitude":-7.6,"tower_accuracy_m":100,"tower_source":"opencellid",
      "ta_distance_known":true,"ta_distance_m":2000,"ta_plus_minus_m":300,"history":[]}}
    """
    let t = try #require(try CellularTowerRPC.decode(Data(reply.utf8)))
    #expect(t.operatorName == "Op" && t.mcc == 604 && t.mnc == 0)
    #expect(t.tower?.source == "opencellid" && t.device == nil)
    #expect(t.carriers.count == 1 && t.neighbors.count == 2)
    let r = try #require(t.neighborRange(t.neighbors[0]))
    // 10 dB weaker: (2000-300)·10^0 … (2000+300)·10^(20/20).
    #expect(abs(r.lowerBound - 1700) < 0.001 && abs(r.upperBound - 23000) < 0.001)
    #expect(t.neighborRange(t.neighbors[1]) == nil) // another channel
}

// MARK: - EasyMesh

private let meshValues: [String: String] = [
    "Device.WUSP_MeshTelemetry.EasyMesh.1.Role": "controller",
    "Device.WUSP_MeshTelemetry.EasyMesh.1.Implementation": "device.ubus",
    "Device.WUSP_MeshTelemetry.EasyMesh.1.Writable": "true",
    "Device.WUSP_MeshTelemetry.EasyMesh.1.SupportedOperations": "ApplyTopology,RemoveStation,RefreshTopology",
    "Device.WUSP_MeshTelemetry.NodeNumberOfEntries": "3",
    "Device.WUSP_MeshTelemetry.Node.1.Hostname": "root",
    "Device.WUSP_MeshTelemetry.Node.1.MACAddress": "AA:AA:AA:AA:AA:01",
    "Device.WUSP_MeshTelemetry.Node.1.HopCount": "0",
    "Device.WUSP_MeshTelemetry.Node.2.Hostname": "sat",
    "Device.WUSP_MeshTelemetry.Node.2.MACAddress": "aa-aa-aa-aa-aa-02",
    "Device.WUSP_MeshTelemetry.Node.2.ParentMACAddress": "AA:AA:AA:AA:AA:01",
    "Device.WUSP_MeshTelemetry.Node.3.Hostname": "dup",
    "Device.WUSP_MeshTelemetry.Node.3.MACAddress": "AA:AA:AA:AA:AA:02",
    "Device.WUSP_MeshTelemetry.Node.4.Hostname": "beyond the count",
    "Device.WUSP_MeshTelemetry.Node.4.MACAddress": "AA:AA:AA:AA:AA:04",
]

@Test func easyMeshParsesAndBuildsTopology() throws {
    let s = snapshot(meshValues)
    #expect(EasyMeshState.present(s))
    let m = EasyMeshState.from(s)
    #expect(m.isController && m.canApplyTopology && !m.canSetMode)
    // The duplicate MAC and the row past the count are dropped.
    #expect(m.nodes.map(\.name) == ["root", "sat"])
    #expect(m.parents() == ["aa:aa:aa:aa:aa:02": "aa:aa:aa:aa:aa:01"])
    let doc = try #require(m.topologyDocument())
    let o = try json(Data(doc.utf8))
    #expect(o["topOptPolicy"] as? String == "strict" && o["convTimeout"] as? Int == 120)
    let devices = try #require(o["deviceArray"] as? [[String: Any]])
    #expect(devices.map { $0["depth"] as? Int } == [0, 1])
    #expect(devices[0]["parentAlId"] as? String == "NULL")
    // A cycle, or two roots, is refused.
    #expect(m.topologyDocument(parents: ["aa:aa:aa:aa:aa:01": "aa:aa:aa:aa:aa:02"]) == nil)
    #expect(m.topologyDocument(parents: ["aa:aa:aa:aa:aa:02": ""]) == nil)
    let (cmd, inputs) = EasyMeshState.removeStation("Home", user: "11:22:33:44:55:66")
    #expect(cmd == "Device.WUSP_MeshTelemetry.EasyMesh.1.RemoveStation()")
    #expect(inputs.map(\.path) == ["Device.WUSP_MeshTelemetry.EasyMesh.1.Station", "Device.WUSP_MeshTelemetry.EasyMesh.1.User"])
    #expect(EasyMeshState.confirmed(WUSPOperateReply(outcome: .success, outputs: [WUSPParam("x.LastOperationStatus", "Success")])))
    #expect(!EasyMeshState.confirmed(WUSPOperateReply(outcome: .success, outputs: [])))
    // While wmeshd runs the mesh, EasyMesh is not shown.
    var withMesh = meshValues
    withMesh["Device.WUSP_WantasticMesh.Installed"] = "true"
    withMesh["Device.WUSP_WantasticMesh.Enable"] = "true"
    let data = DeviceData.from(snapshot(withMesh))
    #expect(data.easyMesh == nil && data.mesh != nil)
}

// MARK: - WantasticMesh (read only)

@Test func wantasticMeshHealthFollowsTheWeb() throws {
    var v: [String: String] = [
        "Device.WUSP_WantasticMesh.Installed": "true", "Device.WUSP_WantasticMesh.Enable": "true",
        "Device.WUSP_WantasticMesh.Status": "running", "Device.WUSP_WantasticMesh.Role": "root",
        "Device.WUSP_WantasticMesh.NodeID": "root", "Device.WUSP_WantasticMesh.NodeNumberOfEntries": "2",
        "Device.WUSP_WantasticMesh.Node.1.ID": "root", "Device.WUSP_WantasticMesh.Node.1.Self": "true",
        "Device.WUSP_WantasticMesh.Node.2.ID": "relay-1", "Device.WUSP_WantasticMesh.Node.2.RTT": "1500",
        "Device.WUSP_WantasticMesh.Node.2.Age": "5", "Device.WUSP_WantasticMesh.Node.2.ReportAge": "5",
        "Device.WUSP_WantasticMesh.Node.2.LinkNumberOfEntries": "1",
        "Device.WUSP_WantasticMesh.Node.2.Link.1.PeerMAC": "AA:BB:CC:DD:EE:FF",
        "Device.WUSP_WantasticMesh.Node.2.Link.1.SignalStrength": "-60",
    ]
    var m = try #require(WMeshState.from(snapshot(v)))
    #expect(m.nodes.map(\.nodeID) == ["root", "relay-1"])
    #expect(m.health().state == .verified)
    #expect(m.health(snapshotStale: true).state == .unknown)
    v["Device.WUSP_WantasticMesh.Node.2.Stale"] = "true"
    m = try #require(WMeshState.from(snapshot(v)))
    #expect(m.health().state == .relaysSilent && m.health().tone == .bad)
    v["Device.WUSP_WantasticMesh.Role"] = "relay"
    m = try #require(WMeshState.from(snapshot(v)))
    #expect(m.health().state == .rootSilent)
    #expect(WMeshState.from(snapshot(["Device.WUSP_WantasticMesh.Enable": "true"])) == nil)
}

// MARK: - OS accounts

@Test func osUserGuardsMatchTheWeb() {
    let s = snapshot([
        "Device.WUSP_OSUsers.Enable": "true", "Device.WUSP_OSUsers.Status": "ok",
        "Device.WUSP_OSUsers.AgentAccount": "Wantastic",
        "Device.WUSP_OSUsers.SupportedOperations": "CreateUser,DeleteUser,Reboot",
        "Device.WUSP_OSUsers.User.1.Name": "admin", "Device.WUSP_OSUsers.User.1.Administrator": "true",
        "Device.WUSP_OSUsers.User.2.Name": "wantastic",
        "Device.WUSP_OSUsers.User.3.Name": "_svc", "Device.WUSP_OSUsers.User.3.AccountType": "system",
        "Device.WUSP_OSUsers.User.4.Name": "guest",
    ])
    let u = OSUsersState.from(s)
    #expect(u.offers("CreateUser") && !u.offers("EnableUser"))
    #expect(u.administratorCount == 1)
    #expect(u.blocked(u.accounts[0], "DeleteUser") == "lastAdmin")
    #expect(u.blocked(u.accounts[0], "GrantAdministrator") == nil)
    #expect(u.blocked(u.accounts[1], "DeleteUser") == "self")
    #expect(u.blocked(u.accounts[2], "DeleteUser") == "system")
    #expect(u.blocked(u.accounts[3], "DeleteUser") == nil)
    var off = u
    off.enabled = false
    #expect(off.blocked(u.accounts[3], "DeleteUser") == "disabled")
    #expect(OSUsersState.deleteWord == "DELETE")
}

// MARK: - Wi-Fi clients

@Test func stationMetricsBoundsAndDedupe() {
    let s = snapshot([
        "Device.WUSP_WiFiTelemetry.StationNumberOfEntries": "3",
        "Device.WUSP_WiFiTelemetry.Station.1.MACAddress": "AA:BB:CC:00:00:01",
        "Device.WUSP_WiFiTelemetry.Station.1.SignalStrength": "-61",
        "Device.WUSP_WiFiTelemetry.Station.1.SNR": "0",
        "Device.WUSP_WiFiTelemetry.Station.1.ExpectedThroughput": "0",
        "Device.WUSP_WiFiTelemetry.Station.1.EstimatedDistance": "12",
        "Device.WUSP_WiFiTelemetry.Station.1.DistanceMethod": "fspl",
        "Device.WUSP_WiFiTelemetry.Station.1.LatencySuccessCount": "0",
        "Device.WUSP_WiFiTelemetry.Station.1.LatencyAverage": "900",
        "Device.WUSP_WiFiTelemetry.Station.2.MACAddress": "aa:bb:cc:00:00:01",
        "Device.WUSP_WiFiTelemetry.Station.3.MACAddress": "AA:BB:CC:00:00:03",
        "Device.WUSP_WiFiTelemetry.Station.3.LatencySuccessCount": "9",
        "Device.WUSP_WiFiTelemetry.Station.3.LatencyLostCount": "1",
        "Device.WUSP_WiFiTelemetry.Station.3.LatencyAverage": "900",
        "Device.WUSP_WiFiTelemetry.Station.4.MACAddress": "AA:BB:CC:00:00:04",
    ])
    let list = WiFiStationMetrics.list(s)
    #expect(list.map(\.id) == [1, 3])
    #expect(list[0].signal == -61 && list[0].snr == nil && list[0].expectedThroughput == nil && list[0].distance == 12)
    #expect(list[0].latencyAverage == nil)
    #expect(list[1].latencyAverage == 900 && list[1].loss == 0.1)
    #expect(WiFiStationMetrics.kbps(150_000) == "150.0 Mbps")
}

// MARK: - Data model

@Test func dataModelLiveAndObjectFilters() {
    let s = snapshot(["Device.WiFi.Radio.1.Channel": "6"], access: ["Device.WiFi.Radio.1.Channel": "readWrite"])
    let supported = [WUSPSupportedDMEntry(path: "Device.WiFi.Radio.1.", access: "", isObject: true),
                     WUSPSupportedDMEntry(path: "Device.WiFi.Radio.1.Channel", access: "readWrite"),
                     WUSPSupportedDMEntry(path: "Device.WiFi.Radio.1.Enable", access: "readWrite")]
    let totals = DataModelBrowser.totals(s, supported: supported)
    #expect(totals.live == 1 && totals.objects == 1 && totals.writable == 2 && totals.all == 3)
    let merged = DataModelBrowser.mergedPaths(s, supported: supported)
    let rows = { (f: DataModelBrowser.Filter) in
        DataModelBrowser.browse(s, paths: merged.paths, filter: f, objects: merged.objects, model: merged.model).groups.flatMap(\.rows).map(\.path)
    }
    #expect(rows(.live) == ["Device.WiFi.Radio.1.Channel"])
    #expect(rows(.objects) == ["Device.WiFi.Radio.1."])
    #expect(rows(.writable) == ["Device.WiFi.Radio.1.Channel", "Device.WiFi.Radio.1.Enable"])
    #expect(rows(.readOnly).isEmpty)
}

// MARK: - Backup download

@Test func snapshotDownloadTicketMatchesThePortal() throws {
    let endpoints = ConsoleEndpoints(base: URL(string: "https://console.example.test")!)
    let r = try SnapshotDownloadClient.ticketRequest(endpoints: endpoints, token: "TOK", userAgent: "UA", id: "snap1", artifact: .binary, peerID: "peer1")
    #expect(r.httpMethod == "POST")
    #expect(r.url?.absoluteString == "https://console.example.test/api/snapshot/download-ticket")
    #expect(r.value(forHTTPHeaderField: "Cookie") == "tenant_session=TOK")
    #expect(r.value(forHTTPHeaderField: "Origin") == endpoints.origin)
    #expect(r.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let body = try json(try #require(r.httpBody))
    #expect(body["id"] as? String == "snap1" && body["artifact"] as? String == "binary" && body["peer_id"] as? String == "peer1")
    #expect(try SnapshotDownloadClient.ticketURL(Data(#"{"url":"/api/snapshot/download?ticket=abc","expires_in":60}"#.utf8), status: 200)
            == "/api/snapshot/download?ticket=abc")
    #expect(throws: SnapshotDownloadError.badTicket) { try SnapshotDownloadClient.ticketURL(Data(#"{"url":"https://evil/x"}"#.utf8), status: 200) }
    #expect(throws: SnapshotDownloadError.refused("snapshot not found")) {
        try SnapshotDownloadClient.ticketURL(Data(#"{"error":"snapshot not found"}"#.utf8), status: 404)
    }
    let response = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil,
                                   headerFields: ["Content-Disposition": "attachment; filename=\"router.rsc\""])!
    #expect(SnapshotDownloadClient.filename(response, fallback: "f") == "router.rsc")
}

// MARK: - Tabs and strings

@Test func roundTwoTabsAppearByTheWebRules() {
    var values = oltValues
    values["Device.WiFi.Radio.1.Name"] = "wlan0"
    values["Device.WiFi.Radio.1.Channel"] = "6"
    let data = DeviceData.from(snapshot(values))
    let tabs = DeviceTabCatalog.tabs(data, stale: false, management: true)
    #expect(tabs.contains(.fiber) && tabs.contains(.links) && tabs.contains(.settings))
    #expect(!tabs.contains(.easyMesh) && !tabs.contains(.wantasticMesh))
    #expect(!DeviceTabCatalog.tabs(data, stale: false, management: false).contains(.fiber))
    #expect(DeviceTabCatalog.tabs(nil, stale: false, management: true, routerOS: true).contains(.links))
}

@Test(arguments: DeviceStrings.languages)
func parity2CatalogIsComplete(_ lang: String) throws {
    let en = try #require(parity2Catalog["en"])
    let other = try #require(parity2Catalog[lang])
    #expect(Set(en.keys) == Set(other.keys))
    for tab in [DeviceTab.fiber, .links, .easyMesh, .wantasticMesh] {
        #expect(DeviceStrings(lang).tabTitle(tab) != tab.titleKey)
    }
    // Sentence case: no all-caps titles.
    for (k, v) in other where lang != "ar" && v.count > 3 && v == v.uppercased() && v != v.lowercased() {
        #expect(["p2.olt.title", "p2.bk.binary"].contains(k) || v.count <= 6, "\(lang) \(k) is all caps")
    }
}

// MARK: - Control schema leniency

@Test func controlSchemaParsesLenientlyLikeTheWeb() throws {
    // The web only requires `path`: an odd field drops that field, never
    // the element or the whole list.
    let raw = """
    {"format":"wusp-olt-controls/1","version":"v",
     "params":[
       {"path":"Device.WUSP_OLT.A.Mode","type":"string","enum":[0,1,"2"],"min":"1","max":4094,"settable":true,"page":"/a/b"},
       {"path":"Device.WUSP_OLT.A.NoName","label":7},
       {"name":"no path"},
       "not an object"
     ],
     "tables":[{"path":"Device.WUSP_OLT.T.{i}.","page":"/t","addable":"true"}],
     "operations":[
       {"path":"Device.WUSP_OLT.Management.SNMP.DeleteCommunity()","effect":"disruptive","confirm":true,"page":"/device/snmp/group",
        "supported":true,"inputs":[{"name":"Index","type":"string","required":true},{"help":"no name"}]}
     ]}
    """
    let s = try #require(OLTControlSchema.parse(raw))
    #expect(s.params.count == 2 && s.tables.count == 1 && s.operations.count == 1)
    #expect(s.params[0].enum == ["0", "1", "2"] && s.params[0].min == 1 && s.params[0].max == 4094)
    #expect(s.params[1].name == "NoName" && s.params[1].label == "7")
    #expect(s.tables[0].addable == true)
    #expect(s.operations[0].inputs?.map(\.name) == ["Index"])
    // A section is named by its section, else the last part of its page.
    let groups = OLTControls.groups(schema: s, values: ["Device.WUSP_OLT.A.Mode": "1"])
    #expect(groups.first?.sections.first?.title == "b")
}

/// The web's static read-only model (536 values, 60 tables), when the hub
/// repository sits next to this one; skipped elsewhere.
@Test func controlSchemaReadsTheWebStaticModel() throws {
    let here = URL(fileURLWithPath: #filePath)
    let path = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ISPApp-TunnelHub/cmd/web/portal/console/src/lib/oltControlModel.static.json").path
    guard let data = FileManager.default.contents(atPath: path) else { return }
    let s = try #require(OLTControlSchema.parse(String(decoding: data, as: UTF8.self)))
    #expect(s.params.count == 536)
    #expect(s.tables.count == 60)
    #expect(s.params.allSatisfy { !$0.path.isEmpty && !$0.name.isEmpty })
}
