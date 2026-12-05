import Foundation
import Testing
@testable import WantasticDevicePages
import WantasticConsoleAPI

// MARK: - Snapshot

@Test func snapshotParsesRawJSONAndBase64() {
    let json = #"[{"path":"Device.DeviceInfo.UpTime","value":3600},{"path":"Device.WiFi.Radio.1.Enable","value":true},{"path":"Device.X.","value":"a"},{"path":"bogus","value":"x"},{"path":"Device.Bad Path","value":"x"},{"path":"Device.Obj.1.V","value":{"nested":1}}]"#
    let raw = WUSPSnapshot.parse(json)
    #expect(raw["Device.DeviceInfo.UpTime"] == "3600")
    #expect(raw.bool("Device.WiFi.Radio.1.Enable") == true)
    #expect(raw["Device.X."] == "a")
    #expect(raw["bogus"] == nil)
    #expect(raw["Device.Bad Path"] == nil)
    #expect(raw["Device.Obj.1.V"] == nil)
    let b64 = WUSPSnapshot.parse(Data(json.utf8).base64EncodedString())
    #expect(b64 == raw)
    #expect(WUSPSnapshot.parse("not json").isEmpty)
    #expect(WUSPSnapshot.parse(nil).isEmpty)
}

@Test func snapshotInstancesAndTypedReads() {
    let s = WUSPSnapshot(values: ["Device.WiFi.Radio.2.Name": "b", "Device.WiFi.Radio.1.Name": "a",
                                  "Device.WiFi.Radio.10.Channel": "36", "Device.WiFi.RadioNumberOfEntries": "3",
                                  "Device.Time.X": "2026-12-05T10:00:00Z", "Device.N": " 4.5 "])
    #expect(s.instances("Device.WiFi.Radio.") == [1, 2, 10])
    #expect(s.int("Device.WiFi.Radio.10.Channel") == 36)
    #expect(s.double("Device.N") == 4.5)
    #expect(s.date("Device.Time.X") != nil)
    #expect(s.string("Device.Missing") == nil)
    #expect(s.subtree("Device.WiFi.Radio.1.").count == 1)
}

@Test func deviceStateDecodesProtojson() throws {
    let snapshot = Data(#"[{"path":"Device.DeviceInfo.ModelName","value":"hAP ax3"}]"#.utf8).base64EncodedString()
    let reply = #"{"state":{"peer_id":"KEY=","last_sync_at":"1764928800","device_snapshot":"\#(snapshot)","manufacturer":"MikroTik"}}"#
    let state = try #require(try WUSPDeviceState.decodeGetReply(Data(reply.utf8)))
    #expect(state.peerID == "KEY=")
    #expect(state.lastSyncAt == Date(timeIntervalSince1970: 1_764_928_800))
    #expect(state.snapshot["Device.DeviceInfo.ModelName"] == "hAP ax3")
    #expect(try WUSPDeviceState.decodeGetReply(Data("{}".utf8)) == nil)
    let list = try WUSPDeviceState.decodeListReply(Data(#"{"states":[{"peer_id":"A"},{"peer_id":"B"}]}"#.utf8))
    #expect(list.map(\.peerID) == ["A", "B"])
}

// MARK: - Models and tabs

private let router = WUSPSnapshot(values: [
    "Device.DeviceInfo.UpTime": "120", "Device.DeviceInfo.MemoryStatus.Total": "1000",
    "Device.DeviceInfo.MemoryStatus.Free": "250",
    "Device.IP.Interface.1.Name": "ether1", "Device.IP.Interface.1.Status": "Up",
    "Device.IP.Interface.1.IPv4Address.1.IPAddress": "192.0.2.1", "Device.IP.Interface.1.IPv6Address.1.IPAddress": "fe80::1",
    "Device.Ethernet.Interface.1.Name": "ether1", "Device.Ethernet.Interface.1.MACAddress": "AA:BB:CC:00:11:22",
    "Device.Ethernet.Interface.1.CurrentBitRate": "1000",
    "Device.WiFi.Radio.1.Name": "wifi1", "Device.WiFi.Radio.1.Channel": "36",
    "Device.WiFi.SSID.1.SSID": "Home", "Device.WiFi.SSID.1.LowerLayers": "Device.WiFi.Radio.1.",
    "Device.WiFi.AccessPoint.1.SSIDReference": "Device.WiFi.SSID.1.",
    "Device.WiFi.AccessPoint.1.AssociatedDevice.1.MACAddress": "11:22:33:44:55:66",
    "Device.WiFi.AccessPoint.1.AssociatedDevice.1.SignalStrength": "-60",
    "Device.Routing.Router.1.IPv4Forwarding.1.DestIPAddress": "10.0.0.0",
    "Device.Routing.Router.1.IPv4Forwarding.1.DestSubnetMask": "255.255.255.0",
])

@Test func modelsReadTheSnapshot() {
    let d = DeviceData.from(router)
    #expect(d.system.memoryUsedFraction == 0.75)
    #expect(d.interfaces.count == 1)
    #expect(d.interfaces[0].ipv4 == ["192.0.2.1"])
    #expect(d.interfaces[0].ipv6.isEmpty)
    #expect(d.interfaces[0].mac == "AA:BB:CC:00:11:22")
    #expect(d.interfaces[0].speedMbps == 1000)
    #expect(d.wifi.radios.first?.channel == 36)
    #expect(d.wifi.ssids.first?.radio == "wifi1")
    #expect(d.wifi.stations.first?.ssid == "Home")
    #expect(d.wifi.stations.first?.bars == 3)
    #expect(d.routes.first?.destination == "10.0.0.0/24")
    #expect(d.remote == nil)
}

@Test func tabsShowOnlyWhatTheDeviceReports() {
    let d = DeviceData.from(router)
    #expect(DeviceTabCatalog.tabs(d, stale: false) == [.overview, .interfaces, .wifi, .routes, .information, .tools])
    #expect(DeviceTabCatalog.tabs(nil, stale: false) == [.overview, .information, .tools])
    #expect(DeviceTabCatalog.tabs(d, stale: true) == [.overview, .information, .tools])
    let cell = DeviceData.from(WUSPSnapshot(values: ["Device.Cellular.Interface.1.Name": "wwan0",
                                                     "Device.Cellular.Interface.1.RSRP": "-90"]))
    #expect(DeviceTabCatalog.tabs(cell, stale: false).contains(.cellular))
    #expect(cell.cellular.modems.first?.bars == 3)
}

@Test func staleMatchesTheWebRule() throws {
    var peer = Peer(id: "p", isOnline: true)
    peer.fingerprint = try JSONDecoder().decode(OSFingerprint.self, from: Data(#"{"osFamily":"routeros"}"#.utf8))
    let now = Date()
    #expect(DeviceTabCatalog.isStale(peer: peer, lastSync: nil, now: now))
    #expect(DeviceTabCatalog.isStale(peer: peer, lastSync: now.addingTimeInterval(-3600), now: now))
    #expect(!DeviceTabCatalog.isStale(peer: peer, lastSync: now.addingTimeInterval(-60), now: now))
    peer.isOnline = false
    #expect(!DeviceTabCatalog.isStale(peer: peer, lastSync: nil, now: now))
    #expect(!DeviceTabCatalog.isStale(peer: Peer(id: "linux", isOnline: true), lastSync: nil, now: now))
}

// MARK: - Remote access

private func remoteSnapshot(_ rows: [(String, String, String, String, String)]) -> WUSPSnapshot {
    var v = ["Device.WUSP_RemoteAccess.Platform": "macos"]
    for (i, r) in rows.enumerated() {
        let p = "Device.WUSP_RemoteAccess.Service.\(i + 1)."
        v[p + "Kind"] = r.0
        v[p + "Port"] = r.1
        v[p + "Enabled"] = r.2
        v[p + "Listening"] = r.3
        v[p + "BindScope"] = r.4
    }
    return WUSPSnapshot(values: v)
}

@Test func resolverOffersOnlyUsableServices() throws {
    let report = try #require(RemoteAccessReport.from(remoteSnapshot([
        ("ssh", "2222", "true", "true", "any"), ("vnc", "5900", "true", "true", "loopback"),
        ("rdp", "3389", "false", "false", "any"),
    ])))
    #expect(report.platform == "macos")
    let endpoints = RemoteAccessResolver.endpoints(report: report, check: nil)
    #expect(endpoints.map(\.kind) == [.ssh])
    #expect(endpoints.first?.port == 2222)
    #expect(RemoteAccessResolver.absences(report: report, check: nil) == [.loopbackOnly(.vnc), .off(.rdp)])
    // "unknown" enablement with a listener counts.
    let unknown = try #require(RemoteAccessReport.from(remoteSnapshot([("vnc", "5900", "unknown", "true", "any")])))
    #expect(RemoteAccessResolver.endpoints(report: unknown, check: nil).map(\.kind) == [.vnc])
    // The report wins over a check; without either, nothing.
    let check = RemoteCheckResult(open: [.rdp], checkedAt: Date())
    #expect(RemoteAccessResolver.endpoints(report: report, check: check).map(\.kind) == [.ssh])
    #expect(RemoteAccessResolver.endpoints(report: nil, check: check).map(\.kind) == [.rdp])
    #expect(RemoteAccessResolver.endpoints(report: nil, check: nil).isEmpty)
    #expect(RemoteAccessResolver.absences(report: nil, check: check) == [.noAnswer(.ssh), .noAnswer(.vnc)])
    #expect(RemoteAccessReport.from(WUSPSnapshot(values: ["Device.DeviceInfo.UpTime": "1"])) == nil)
}

@Test func checkRunsOnlyWithoutAReportAndWhenReachable() throws {
    let report = try #require(RemoteAccessReport.from(remoteSnapshot([("ssh", "22", "true", "true", "any")])))
    #expect(!RemoteAccessResolver.mayCheck(report: report, access: .ok))
    #expect(RemoteAccessResolver.mayCheck(report: nil, access: .ok))
    #expect(!RemoteAccessResolver.mayCheck(report: nil, access: .tunnelDown))
    #expect(!RemoteAccessResolver.mayCheck(report: nil, access: .otherAccount("Work")))
}

private actor PortLog {
    var seen: [String] = []
    func add(_ s: String) { seen.append(s) }
}

@Test func reachabilityCheckTouchesOnlyTheThreePorts() async {
    let log = PortLog()
    let result = await ReachabilityCheck.run(host: "10.0.0.2", probe: { host, port, timeout in
        await log.add("\(host):\(port)")
        #expect(timeout == .milliseconds(1500))
        return port == 22
    })
    #expect(await log.seen.sorted() == ["10.0.0.2:22", "10.0.0.2:3389", "10.0.0.2:5900"])
    #expect(result.open == [.ssh])
}

@Test func directAccessOrder() {
    #expect(DirectAccess.evaluate(tunnelUp: false, account: .same, deviceOnline: true, deviceName: "a",
                                  hasAddress: true, vpnAccountName: nil) == .tunnelDown)
    #expect(DirectAccess.evaluate(tunnelUp: true, account: .different, deviceOnline: true, deviceName: "a",
                                  hasAddress: true, vpnAccountName: "Work") == .otherAccount("Work"))
    #expect(DirectAccess.evaluate(tunnelUp: true, account: .same, deviceOnline: false, deviceName: "a",
                                  hasAddress: true, vpnAccountName: nil) == .offline("a"))
    #expect(DirectAccess.evaluate(tunnelUp: true, account: .same, deviceOnline: true, deviceName: "a",
                                  hasAddress: true, vpnAccountName: nil) == .ok)
    // Unproven is never a block.
    #expect(DirectAccess.evaluate(tunnelUp: true, account: .unknown, deviceOnline: true, deviceName: "a",
                                  hasAddress: true, vpnAccountName: "Work") == .ok)
}

@MainActor
@Test func checkCacheExpiresAndResetsOnReconnect() {
    let cache = RemoteCheckCache()
    let now = Date()
    cache.store(RemoteCheckResult(open: [.ssh], checkedAt: now), for: "k")
    #expect(cache.result(for: "k", now: now.addingTimeInterval(60)) != nil)
    #expect(cache.result(for: "k", now: now.addingTimeInterval(601)) == nil)
    cache.tunnelReconnected()
    #expect(cache.result(for: "k", now: now) == nil)
}

// MARK: - Launch targets

@Test func rdpFileHasNoCredentials() {
    let text = RDPFile.contents(address: "10.255.0.8/32", port: 3389, nla: true)
    #expect(text.contains("full address:s:10.255.0.8:3389"))
    #expect(text.contains("prompt for credentials:i:1"))
    #expect(text.contains("enablecredsspsupport:i:1"))
    #expect(!text.lowercased().contains("username"))
    #expect(!text.lowercased().contains("password"))
    #expect(RDPFile.contents(address: "fd00::8", nla: false).contains("full address:s:[fd00::8]:3389"))
    #expect(RDPFile.fileName(for: "Office PC/1") == "Office-PC-1.rdp")
    #expect(RDPFile.fileName(for: "///") == "device.rdp")
}

@Test func launchURLs() {
    #expect(LaunchTargets.vncURL(address: "10.0.0.2")?.absoluteString == "vnc://10.0.0.2")
    #expect(LaunchTargets.vncURL(address: "10.0.0.2", port: 5901)?.absoluteString == "vnc://10.0.0.2:5901")
    #expect(LaunchTargets.webURL(address: "fd00::1", port: 8443, https: true)?.absoluteString == "https://[fd00::1]:8443/")
    #expect(LaunchTargets.webURL(address: "10.0.0.2", port: 80, https: false)?.absoluteString == "http://10.0.0.2/")
    #expect(LaunchTargets.sshCommand(user: "admin", address: "10.0.0.2/32") == "ssh admin@10.0.0.2")
    #expect(LaunchTargets.sshCommand(user: "root", address: "10.0.0.2", port: 2222) == "ssh -p 2222 root@10.0.0.2")
    #expect(LaunchTargets.winboxArguments(address: "10.0.0.2", user: "admin") == ["10.0.0.2:8291", "admin"])
    #expect(LaunchTargets.winboxArguments(address: "10.0.0.2", user: "") == ["10.0.0.2:8291"])
}

@Test func webPortMatchesTheWebConsoleRanking() {
    let base = [DiscoveredPort(port: 22, service: "ssh"), DiscoveredPort(port: 8291, service: "winbox"),
                DiscoveredPort(port: 80, service: "http"), DiscoveredPort(port: 443, service: "https")]
    #expect(WebPortPicker.scanned(base)?.port == 443)
    #expect(WebPortPicker.scanned(base + [DiscoveredPort(port: 8080, isWebpage: true)])?.port == 8080)
    #expect(WebPortPicker.scanned([DiscoveredPort(port: 22, service: "ssh"),
                                   DiscoveredPort(port: 53, service: "dns", protocol: "udp")]) == nil)
    #expect(WebPortPicker.choose(ports: [], family: "RouterOS") == .init(port: 80, https: false, scanned: false))
    #expect(WebPortPicker.choose(ports: [], family: "macos") == nil)
}

// MARK: - Traceroute and ping

@Test func traceParsesTimeExceededAndEcho() {
    let echo = Traceroute.echoRequest(sequence: 0x1234)
    #expect(Traceroute.checksum(echo) == 0)
    // An IPv4 header (20 bytes), then ICMP time exceeded quoting our request.
    var ip = [UInt8](repeating: 0, count: 20)
    ip[0] = 0x45
    let timeExceeded = ip + [11, 0, 0, 0, 0, 0, 0, 0] + ip + Array(echo.prefix(8))
    #expect(Traceroute.parse(timeExceeded) == ICMPReply(kind: .timeExceeded, sequence: 0x1234))
    let reply = ip + [0, 0, 0, 0, 0x57, 0x54, 0x12, 0x34]
    #expect(Traceroute.parse(reply) == ICMPReply(kind: .echoReply, sequence: 0x1234))
    #expect(Traceroute.parse([8, 0, 0]) == nil)
}

@Test func pingStats() {
    let s = PingStats.from([10, nil, 20, 14])
    #expect(s.sent == 4 && s.received == 3)
    #expect(s.minMs == 10 && s.maxMs == 20)
    #expect(s.lossPercent == 25)
    #expect(s.jitterMs == 8)
    #expect(PingStats.from([nil, nil]).avgMs == nil)
}

// MARK: - Strings

@Test(arguments: DeviceStrings.languages)
func deviceStringsAreComplete(_ lang: String) throws {
    let en = try #require(deviceCatalog["en"])
    let other = try #require(deviceCatalog[lang])
    let missing = Set(en.keys).subtracting(other.keys).sorted()
    #expect(missing.isEmpty, "\(lang) misses \(missing)")
    for (key, value) in en {
        let placeholders = Set(value.matches(of: /\{[a-z]+\}/).map { String($0.output) })
        let translated = Set((other[key] ?? "").matches(of: /\{[a-z]+\}/).map { String($0.output) })
        #expect(placeholders == translated, "\(lang) \(key)")
    }
}
