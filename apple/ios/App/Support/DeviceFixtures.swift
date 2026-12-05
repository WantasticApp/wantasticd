// The device pages' Debug fixtures, shared by the Mac main window and the
// iOS app (both targets list this file; it is wrapped in #if DEBUG, so
// Release builds carry none of it). Stored WUSP snapshots in the hub's
// path/value shape, keyed by the fixture tunnel's peer keys, and a hub ping
// that answers without a network.
#if DEBUG
import Foundation
import WantasticConsoleAPI
import WantasticDevicePages

/// Stored WUSP snapshots for the fixture devices (the same path/value shape
/// the hub stores).
struct FixtureDeviceAPI: DeviceAPI {
    /// The fixture tunnel's peer keys (FixtureCore): console devices join
    /// the tunnel's peers by them.
    nonisolated static func peerKey(_ n: Int) -> String {
        String(format: "peer%02d", n) + String(repeating: "x", count: 36) + "="
    }

    func deviceState(publicKey: String) async throws -> WUSPDeviceState? {
        try? await Task.sleep(for: .milliseconds(250))
        guard let values = Self.snapshots[publicKey] else { return nil }
        // Settings the agent reports as writable, so the write controls show
        // (Wi-Fi, DHCP, DNS, time, accounts and the ONU/OLT settings).
        let writable = ["Device.WiFi.SSID.", "Device.WiFi.AccessPoint.", "Device.WiFi.Radio.", "Device.DHCPv4.Server.",
                        "Device.DNS.", "Device.Time.", "Device.Users.", "Device.WUSP_ONU.Network.", "Device.DeviceInfo.X_"]
        var access: [String: String] = [:]
        for path in values.keys where writable.contains(where: path.hasPrefix) { access[path] = "readWrite" }
        return WUSPDeviceState(peerID: publicKey, lastSyncAt: Date().addingTimeInterval(-240),
                               snapshot: WUSPSnapshot(values: values, access: access))
    }

    /// Canned console replies for the RouterOS workspace, backups, wireless
    /// links and the cell tower (the shapes the hub sends).
    func rpc(_ service: String, _ method: String, json: Data, timeout: Duration) async throws -> Data {
        try? await Task.sleep(for: .milliseconds(200))
        let body = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
        let reply: String
        switch method {
        case "GetOverview":
            reply = #"{"success":true,"capability":{"api_ready":true,"api_port":8729,"api_tls":true,"preferred_username":"admin","last_validated":"2026-12-05T09:40:00Z"},"identity":{"identity":"home-router","version":"7.16.2 (stable)","board_name":"hAP ax³"},"system_resource":{"cpu-load":"7","uptime":"1w5d3h","free-memory":"802000000","total-memory":"1048576000","architecture-name":"arm64"},"routerboard":{"serial-number":"HER0A1B2C3","model":"C53UiG+5HPaxD2HPaxD"}}"#
        case "ListResource":
            let resource = body["resource"] as? Int ?? 0
            reply = Self.routerOSTables[resource] ?? #"{"success":true,"records":[]}"#
        case "AddResource", "UpdateResource", "DeleteResource", "ConfigureAccess":
            reply = #"{"success":true,"capability":{"api_ready":true}}"#
        case "ListSnapshots":
            let snap = Data(#"[{"path":"Device.DeviceInfo.ModelName","value":"hAP ax3"},{"path":"Device.WiFi.SSID.1.SSID","value":"Home"}]"#.utf8).base64EncodedString()
            reply = #"{"snapshots":[{"id":"s3","name":"Before RouterOS 7.16 upgrade","peer_id":"p3","protocol":"wusp","created_at":"1796380000","device_snapshot":"\#(snap)"},{"id":"s2","name":"Nightly export","peer_id":"p3","protocol":"mikrotik","created_at":"1796293600","has_backup":true,"backup_size":48213,"has_export":true,"export_size":9120},{"id":"s1","name":"First setup","peer_id":"p3","protocol":"wusp","created_at":"1795000000","device_snapshot":"\#(snap)"}]}"#
        case "GetTenantLinks":
            reply = #"{"links":[{"id":"l1","confidence":"confirmed","ssid":"backhaul-north","frequency_mhz":5805,"width_mhz":40,"distance":{"known":true,"meters":2350},"latency":{"known":true,"avg_us":1800,"loss_permille":4},"to_remote":{"phy_rate_bps":433000000,"has_airtime":true,"airtime_permille":310,"modulation":{"nx":8,"name":"256QAM","nss":2}},"to_local":{"phy_rate_bps":390000000,"has_airtime":true,"airtime_permille":220,"modulation":{"nx":6,"name":"64QAM","nss":2}},"local":{"peer_id":"p3","name":"home-router","managed":true,"rf":{"has_signal":true,"signal_dbm":-58,"chain_dbm":[-57,-60]},"antenna":{"has_antenna_gain":true,"antenna_gain_dbi":23,"has_antenna_height":true,"antenna_height_m":18}},"remote":{"peer_id":"p8","name":"office-5g","managed":true,"rf":{"has_signal":true,"signal_dbm":-61,"chain_dbm":[-60,-63]}}}]}"#
        case "GetTenantCellularTower":
            let now = Int(Date().timeIntervalSince1970)
            let history = (0..<24).map { i -> String in
                let t = now - (23 - i) * 3600
                let rsrp = -96 + Int(4 * sin(Double(i) / 3))
                let sinr = 11 + Int(3 * cos(Double(i) / 4))
                return #"{"time":"\#(t)","rsrp":\#(rsrp),"rsrq":-10,"sinr":\#(sinr),"pci":211,"cell_id":"2A91F03"}"#
            }.joined(separator: ",")
            reply = #"{"tower":{"rat":"LTE","band":"B3","pci":211,"earfcn":1300,"cell_id":"2A91F03","rsrp":-88,"rsrq":-10.5,"sinr":14.2,"operator":"Telekom.de","mcc":262,"mnc":1,"carriers":[{"role":"PCC","rat":"LTE","band":"B3","earfcn":1300,"pci":211,"rsrp":-88},{"role":"SCC","rat":"NR","band":"n78","earfcn":636666,"pci":504,"rsrp":-91}],"neighbors":[{"rat":"LTE","frequency":1300,"pci":212,"rsrp":-97},{"rat":"LTE","frequency":1300,"pci":88,"rsrp":-104}],"tower_known":true,"tower_latitude":52.5235,"tower_longitude":13.4115,"tower_accuracy_m":150,"tower_source":"opencellid","device_known":true,"device_latitude":52.5200,"device_longitude":13.4050,"ta_distance_known":true,"ta_distance_m":620,"ta_plus_minus_m":78,"collected_at":"2026-12-05T10:00:00Z","history":[\#(history)]}}"#
        default:
            reply = #"{"success":true}"#
        }
        return Data(reply.utf8)
    }

    /// RouterOS tables by the hub's resource number (RouterOSResource).
    static let routerOSTables: [Int: String] = {
        let interfaces = #"{"success":true,"records":[{"id":"*1","fields":{"name":"ether1","type":"ether","mtu":"1500","running":"true","comment":"WAN uplink"}},{"id":"*2","fields":{"name":"ether2","type":"ether","mtu":"1500","running":"true"}},{"id":"*3","fields":{"name":"ether5","type":"ether","mtu":"1500","running":"false","disabled":"true"}},{"id":"*4","fields":{"name":"bridge","type":"bridge","mtu":"1500","running":"true"}},{"id":"*5","fields":{"name":"wifi1","type":"wifi","mtu":"1500","running":"true"}}],"observed_at":"2026-12-05T10:00:00Z"}"#
        let addresses = #"{"success":true,"records":[{"id":"*1","fields":{"address":"192.168.88.1/24","interface":"bridge","network":"192.168.88.0"}},{"id":"*2","fields":{"address":"198.51.100.7/24","interface":"ether1","network":"198.51.100.0","dynamic":"true"}}]}"#
        return [RouterOSResource.interfaces.rawValue: interfaces, RouterOSResource.addresses.rawValue: addresses]
    }()

    func syncDeviceState(publicKey: String) async throws {
        try? await Task.sleep(for: .milliseconds(900))
    }

    func listDeviceStates() async throws -> [WUSPDeviceState] {
        Self.snapshots.map { WUSPDeviceState(peerID: $0.key, snapshot: WUSPSnapshot(values: $0.value)) }
    }

    func hubPing(peerID: String, count: Int) async throws -> AsyncThrowingStream<PingEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                for i in 1...count {
                    try? await Task.sleep(for: .milliseconds(250))
                    let json = #"{"sequence":\#(i),"rtt_ms":\#(30 + Double(i % 3) * 1.7),"success":true}"#
                    if let e = try? JSONDecoder.console.decode(PingEvent.self, from: Data(json.utf8)) { continuation.yield(e) }
                }
                continuation.finish()
            }
        }
    }

    static func remote(_ services: [(String, Int, String, Bool)], platform: String) -> [String: String] {
        var v = ["Device.WUSP_RemoteAccess.CollectedAt": "2026-12-05T10:00:00Z",
                 "Device.WUSP_RemoteAccess.Platform": platform,
                 "Device.WUSP_RemoteAccess.ServiceNumberOfEntries": "\(services.count)"]
        for (i, s) in services.enumerated() {
            let p = "Device.WUSP_RemoteAccess.Service.\(i + 1)."
            v[p + "Kind"] = s.0
            v[p + "Port"] = "\(s.1)"
            v[p + "Product"] = s.2
            v[p + "Enabled"] = s.3 ? "true" : "false"
            v[p + "Listening"] = s.3 ? "true" : "false"
            v[p + "BindScope"] = "any"
        }
        return v
    }

    static func system(_ manufacturer: String, _ model: String, _ software: String, uptime: Int, cpu: Int,
                       memTotal: Int, memFree: Int) -> [String: String] {
        ["Device.DeviceInfo.Manufacturer": manufacturer, "Device.DeviceInfo.ModelName": model,
         "Device.DeviceInfo.SoftwareVersion": software, "Device.DeviceInfo.HardwareVersion": "rev2",
         "Device.DeviceInfo.SerialNumber": "HG3092K7W1", "Device.DeviceInfo.UpTime": "\(uptime)",
         "Device.DeviceInfo.ProcessStatus.CPUUsage": "\(cpu)", "Device.DeviceInfo.MemoryStatus.Total": "\(memTotal)",
         "Device.DeviceInfo.MemoryStatus.Free": "\(memFree)"]
    }

    static func iface(_ i: Int, _ name: String, _ ip: String, mac: String, rx: Int, tx: Int, up: Bool = true) -> [String: String] {
        let p = "Device.IP.Interface.\(i)."
        let e = "Device.Ethernet.Interface.\(i)."
        return [p + "Name": name, p + "Status": up ? "Up" : "Down", p + "Enable": "true",
                p + "IPv4Address.1.IPAddress": ip, p + "Stats.BytesReceived": "\(rx)", p + "Stats.BytesSent": "\(tx)",
                e + "Name": name, e + "MACAddress": mac, e + "CurrentBitRate": up ? "1000" : "0"]
    }

    static let snapshots: [String: [String: String]] = {
        var router = system("MikroTik", "hAP ax³", "RouterOS 7.16.2", uptime: 1_036_800, cpu: 7, memTotal: 1_048_576,
                            memFree: 802_000)
        router.merge(iface(1, "ether1", "198.51.100.7", mac: "48:A9:8A:10:22:01", rx: 92_000_000_000, tx: 11_500_000_000)) { $1 }
        router.merge(iface(2, "bridge", "192.168.88.1", mac: "48:A9:8A:10:22:02", rx: 8_100_000_000, tx: 61_000_000_000)) { $1 }
        router.merge(iface(3, "ether5", "", mac: "48:A9:8A:10:22:05", rx: 0, tx: 0, up: false)) { $1 }
        router["Device.IP.Interface.3.IPv4Address.1.IPAddress"] = nil
        for (k, v) in [
            "Device.WiFi.Radio.1.Name": "wifi1", "Device.WiFi.Radio.1.OperatingFrequencyBand": "5GHz",
            "Device.WiFi.Radio.1.Channel": "36", "Device.WiFi.Radio.1.CurrentOperatingChannelBandwidth": "80MHz",
            "Device.WiFi.Radio.1.OperatingStandards": "ax", "Device.WiFi.Radio.1.Status": "Up",
            "Device.WiFi.Radio.1.Enable": "true", "Device.WiFi.Radio.1.AutoChannelEnable": "true",
            "Device.WiFi.Radio.1.Stats.Noise": "-96", "Device.WiFi.Radio.1.TransmitPower": "100",
            "Device.WiFi.Radio.2.Name": "wifi2", "Device.WiFi.Radio.2.OperatingFrequencyBand": "2.4GHz",
            "Device.WiFi.Radio.2.Channel": "6", "Device.WiFi.Radio.2.CurrentOperatingChannelBandwidth": "20MHz",
            "Device.WiFi.Radio.2.OperatingStandards": "b,g,n,ax", "Device.WiFi.Radio.2.Status": "Up",
            "Device.WiFi.Radio.2.Enable": "true", "Device.WiFi.Radio.2.Stats.Noise": "-91",
            "Device.WiFi.SSID.1.SSID": "Home", "Device.WiFi.SSID.1.BSSID": "48:A9:8A:10:22:10",
            "Device.WiFi.SSID.1.Status": "Up", "Device.WiFi.SSID.1.Enable": "true",
            "Device.WiFi.SSID.1.LowerLayers": "Device.WiFi.Radio.1.",
            "Device.WiFi.SSID.2.SSID": "Home-IoT", "Device.WiFi.SSID.2.BSSID": "48:A9:8A:10:22:11",
            "Device.WiFi.SSID.2.Status": "Up", "Device.WiFi.SSID.2.Enable": "true",
            "Device.WiFi.SSID.2.LowerLayers": "Device.WiFi.Radio.2.",
            "Device.WiFi.AccessPoint.1.SSIDReference": "Device.WiFi.SSID.1.",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.1.MACAddress": "3C:22:FB:41:0A:9E",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.1.SignalStrength": "-52",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.1.LastDataDownlinkRate": "1200900",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.1.OperatingStandard": "ax",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.1.Stats.BytesReceived": "4100000000",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.1.Stats.BytesSent": "38000000000",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.2.MACAddress": "F0:18:98:77:12:C4",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.2.SignalStrength": "-71",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.2.LastDataDownlinkRate": "286000",
            "Device.WiFi.AccessPoint.1.AssociatedDevice.2.OperatingStandard": "ac",
            "Device.WiFi.AccessPoint.2.SSIDReference": "Device.WiFi.SSID.2.",
            "Device.WiFi.AccessPoint.2.AssociatedDevice.1.MACAddress": "D8:F1:5B:0C:33:7A",
            "Device.WiFi.AccessPoint.2.AssociatedDevice.1.SignalStrength": "-63",
            "Device.WiFi.AccessPoint.2.AssociatedDevice.1.LastDataDownlinkRate": "72000",
            "Device.WiFi.AccessPoint.2.AssociatedDevice.1.OperatingStandard": "n",
            "Device.Firewall.Enable": "true", "Device.Firewall.Type": "Stateful", "Device.Firewall.Config": "Advanced",
            "Device.NAT.InterfaceSetting.1.Enable": "true", "Device.NAT.PortMapping.1.Enable": "true",
            "Device.Routing.Router.1.IPv4Forwarding.1.DestIPAddress": "0.0.0.0",
            "Device.Routing.Router.1.IPv4Forwarding.1.DestSubnetMask": "0.0.0.0",
            "Device.Routing.Router.1.IPv4Forwarding.1.GatewayIPAddress": "198.51.100.1",
            "Device.Routing.Router.1.IPv4Forwarding.1.Interface": "ether1",
            "Device.Routing.Router.1.IPv4Forwarding.1.ForwardingMetric": "1",
            "Device.Routing.Router.1.IPv4Forwarding.1.Origin": "DHCPv4",
            "Device.Routing.Router.1.IPv4Forwarding.2.DestIPAddress": "192.168.88.0",
            "Device.Routing.Router.1.IPv4Forwarding.2.DestSubnetMask": "255.255.255.0",
            "Device.Routing.Router.1.IPv4Forwarding.2.Interface": "bridge",
            "Device.Routing.Router.1.IPv4Forwarding.2.Origin": "Static",
            "Device.DNS.Client.Server.1.DNSServer": "1.1.1.1", "Device.DNS.Client.Server.2.DNSServer": "9.9.9.9",
            "Device.DHCPv4.Server.Pool.1.Client.1.Chaddr": "3C:22:FB:41:0A:9E",
            "Device.DHCPv4.Server.Pool.1.Client.1.IPv4Address.1.IPAddress": "192.168.88.23",
            "Device.DHCPv4.Server.Pool.1.Client.1.Option.12.Value": "alex-macbook",
            "Device.DHCPv4.Server.Pool.1.Client.2.Chaddr": "D8:F1:5B:0C:33:7A",
            "Device.DHCPv4.Server.Pool.1.Client.2.IPv4Address.1.IPAddress": "192.168.88.40",
            "Device.DHCPv4.Server.Pool.1.Client.2.Option.12.Value": "thermostat",
            "Device.WUSP_NetworkTelemetry.SpeedTest.DownloadBps": "487000000",
            "Device.WUSP_NetworkTelemetry.SpeedTest.UploadBps": "92000000",
            "Device.WUSP_NetworkTelemetry.SpeedTest.LatencyMilliseconds": "9",
            "Device.WUSP_NetworkTelemetry.SpeedTest.ObservedAt": "\(Int(Date().timeIntervalSince1970) - 30_000)",
            // Devices on its networks (the LAN tab).
            "Device.WUSP_Neighbors.Neighbor.1.IPv4Address": "192.168.88.23",
            "Device.WUSP_Neighbors.Neighbor.1.MACAddress": "3C:22:FB:41:0A:9E",
            "Device.WUSP_Neighbors.Neighbor.1.HostName": "alex-macbook", "Device.WUSP_Neighbors.Neighbor.1.Vendor": "Apple",
            "Device.WUSP_Neighbors.Neighbor.1.Interface": "bridge", "Device.WUSP_Neighbors.Neighbor.1.Reachable": "true",
            "Device.WUSP_Neighbors.Neighbor.2.IPv4Address": "192.168.88.40",
            "Device.WUSP_Neighbors.Neighbor.2.MACAddress": "D8:F1:5B:0C:33:7A",
            "Device.WUSP_Neighbors.Neighbor.2.HostName": "thermostat", "Device.WUSP_Neighbors.Neighbor.2.Vendor": "Ecobee",
            "Device.WUSP_Neighbors.Neighbor.2.Interface": "bridge", "Device.WUSP_Neighbors.Neighbor.2.Reachable": "false",
            "Device.WUSP_Neighbors.Neighbor.2.LastSeenTime": "2026-12-05T08:12:00Z",
            "Device.WUSP_Neighbors.Neighbor.3.IPv4Address": "198.51.100.1",
            "Device.WUSP_Neighbors.Neighbor.3.MACAddress": "00:1B:21:3A:0F:01", "Device.WUSP_Neighbors.Neighbor.3.Vendor": "Intel",
            "Device.WUSP_Neighbors.Neighbor.3.Interface": "ether1", "Device.WUSP_Neighbors.Neighbor.3.IsGateway": "true",
            "Device.WUSP_Neighbors.Neighbor.3.Reachable": "true",
        ] { router[k] = v }

        var linux = system("Supermicro", "SYS-5019C", "Ubuntu 24.04.1 LTS", uptime: 3_888_000, cpu: 23,
                           memTotal: 65_536_000, memFree: 21_000_000)
        linux.merge(iface(1, "eno1", "192.168.10.20", mac: "AC:1F:6B:21:04:9A", rx: 410_000_000_000, tx: 96_000_000_000)) { $1 }
        linux.merge(iface(2, "docker0", "172.17.0.1", mac: "02:42:9C:11:0A:01", rx: 2_000_000_000, tx: 1_100_000_000)) { $1 }
        linux["Device.WUSP_Storage.Volume.1.MountPoint"] = "/"
        linux["Device.WUSP_Storage.Volume.1.TotalKB"] = "960000000"
        linux["Device.WUSP_Storage.Volume.1.UsedKB"] = "612000000"
        linux.merge(remote([("ssh", 22, "OpenSSH Server", true)], platform: "linux")) { $1 }

        var mac = system("Apple", "MacBook Pro", "macOS 26.1", uptime: 302_400, cpu: 12, memTotal: 33_554_432,
                         memFree: 9_100_000)
        mac.merge(iface(1, "en0", "192.168.88.23", mac: "3C:22:FB:41:0A:9E", rx: 41_000_000_000, tx: 6_200_000_000)) { $1 }
        mac.merge(remote([("ssh", 22, "macOS Remote Login", true), ("vnc", 5900, "macOS Screen Sharing", true)],
                         platform: "macos")) { $1 }
        for (k, v) in ["Device.WUSP_OSUsers.Platform": "macos", "Device.WUSP_OSUsers.Status": "ok",
                       "Device.WUSP_OSUsers.User.1.Name": "alex", "Device.WUSP_OSUsers.User.1.FullName": "Alex Example",
                       "Device.WUSP_OSUsers.User.1.Administrator": "true", "Device.WUSP_OSUsers.User.1.Enabled": "true",
                       "Device.WUSP_OSUsers.User.1.LoggedIn": "true",
                       "Device.WUSP_OSUsers.User.2.Name": "guest", "Device.WUSP_OSUsers.User.2.Enabled": "false",
                       "Device.WUSP_OSUsers.Session.1.Account": "alex", "Device.WUSP_OSUsers.Session.1.Type": "console",
                       "Device.WUSP_OSUsers.Session.1.SessionID": "console-501"] { mac[k] = v }

        var windows = system("Dell", "Precision 3680", "Windows 11 Pro 24H2", uptime: 86_400, cpu: 31,
                             memTotal: 33_554_432, memFree: 14_000_000)
        windows.merge(iface(1, "Ethernet", "192.168.88.51", mac: "B0:7B:25:90:1C:02", rx: 9_000_000_000, tx: 2_000_000_000)) { $1 }
        windows.merge(remote([("rdp", 3389, "Windows Remote Desktop", true), ("ssh", 22, "OpenSSH Server", false)],
                             platform: "windows")) { $1 }
        windows["Device.WUSP_RemoteAccess.Service.1.RequiresNLA"] = "true"

        var cpe = system("Quectel", "RM520N-GL 5G CPE", "OpenWrt 23.05.5", uptime: 640_000, cpu: 18, memTotal: 524_288,
                         memFree: 210_000)
        cpe.merge(iface(1, "wwan0", "100.71.20.9", mac: "02:50:F4:00:00:01", rx: 210_000_000_000, tx: 31_000_000_000)) { $1 }
        for (k, v) in [
            "Device.Cellular.Interface.1.Name": "wwan0", "Device.Cellular.Interface.1.Status": "Up",
            "Device.Cellular.Interface.1.CurrentAccessTechnology": "5G NSA",
            "Device.Cellular.Interface.1.NetworkInUse": "Telekom.de",
            "Device.Cellular.Interface.1.RSRP": "-88", "Device.Cellular.Interface.1.RSRQ": "-10.5",
            "Device.Cellular.Interface.1.SINR": "14.2", "Device.Cellular.Interface.1.IMEI": "861234051234567",
            "Device.Cellular.Interface.1.Stats.BytesReceived": "210000000000",
            "Device.Cellular.Interface.1.Stats.BytesSent": "31000000000",
            "Device.Cellular.AccessPoint.1.APN": "internet.telekom",
            "Device.WUSP_CellularTelemetry.Interface.1.Band": "n78", "Device.WUSP_CellularTelemetry.Interface.1.CellID": "2A91F03",
            "Device.WUSP_CellularTelemetry.Interface.1.Manufacturer": "Quectel",
            "Device.WUSP_CellularTelemetry.Interface.1.Model": "RM520N-GL",
            "Device.WUSP_CellularTelemetry.Interface.1.IPv4Address": "100.71.20.9",
            "Device.WUSP_CellularTelemetry.Interface.1.TemperatureC": "47",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.1.Role": "PCC",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.1.RAT": "LTE",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.1.Band": "B3",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.1.PCI": "211",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.1.RSRP": "-88",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.1.RSRQ": "-10.5",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.1.SINR": "14.2",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.2.Role": "SCC",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.2.RAT": "NR",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.2.Band": "n78",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.2.PCI": "504",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.2.RSRP": "-91",
            "Device.WUSP_CellularTelemetry.Interface.1.Carrier.2.SINR": "11.8",
            "Device.WUSP_GNSS.Receiver.1.Latitude": "52.5200", "Device.WUSP_GNSS.Receiver.1.Longitude": "13.4050",
        ] { cpe[k] = v }

        // A GPON OLT with 2 PON ports and 6 ONUs (the Fiber tab, OLT).
        var olt = system("C-Data", "FD1608S-B1", "V1.6.2", uptime: 3_456_000, cpu: 23, memTotal: 524_288, memFree: 201_000)
        for (k, v) in [
            "Device.WUSP_OLT.Installed": "true", "Device.WUSP_OLT.Status": "ok", "Device.WUSP_OLT.Temperature": "46",
            "Device.WUSP_OLT.TemperatureAlarmHigh": "70", "Device.WUSP_OLT.CpuPercent": "23", "Device.WUSP_OLT.AutoSave": "true",
            "Device.WUSP_OLT.Model": "FD1608S-B1", "Device.WUSP_OLT.FirmwareVersion": "V1.6.2",
            "Device.WUSP_OLT.SupportedOperations": "ONU.Reboot, ONU.Disable, ONU.Enable, ONU.Reset, ONU.SetDescription, ONU.Deauthorize",
            "Device.WUSP_OLT.PONPort.1.Name": "pon1", "Device.WUSP_OLT.PONPort.1.Type": "pon", "Device.WUSP_OLT.PONPort.1.Status": "up",
            "Device.WUSP_OLT.PONPort.2.Name": "pon2", "Device.WUSP_OLT.PONPort.2.Type": "pon", "Device.WUSP_OLT.PONPort.2.Status": "up",
            "Device.WUSP_OLT.PONPort.3.Name": "ge1", "Device.WUSP_OLT.PONPort.3.Type": "ge", "Device.WUSP_OLT.PONPort.3.Status": "up",
            "Device.WUSP_OLT.PONPort.3.Speed": "1000",
            "Device.WUSP_OLT.LineProfile.1.ID": "10", "Device.WUSP_OLT.LineProfile.1.Name": "100M",
            "Device.WUSP_OLT.LineProfile.2.ID": "20", "Device.WUSP_OLT.LineProfile.2.Name": "500M",
        ] { olt[k] = v }
        let onus: [(String, String, String, String, String)] = [
            ("0/1/1", "pon1", "CDTC1A2B3C01", "online", "-21.4"), ("0/1/2", "pon1", "CDTC1A2B3C02", "online", "-24.9"),
            ("0/1/3", "pon1", "ZTEGC0FFEE03", "offline", ""), ("0/2/1", "pon2", "HWTC7788AA01", "online", "-19.8"),
            ("0/2/2", "pon2", "HWTC7788AA02", "online", "-27.6"), ("0/2/3", "pon2", "CDTC1A2B3C06", "online", "-22.3"),
        ]
        for (i, onu) in onus.enumerated() {
            let n = i + 1
            olt["Device.WUSP_OLT.ONU.\(n).Index"] = onu.0
            olt["Device.WUSP_OLT.ONU.\(n).PONPort"] = onu.1
            olt["Device.WUSP_OLT.ONU.\(n).SerialNumber"] = onu.2
            olt["Device.WUSP_OLT.ONU.\(n).Status"] = onu.3
            if !onu.4.isEmpty { olt["Device.WUSP_OLT.ONU.\(n).RxPower"] = onu.4 }
            olt["Device.WUSP_OLT.ONU.\(n).LastDownCause"] = onu.3 == "offline" ? "dying-gasp" : "--"
            olt["Device.WUSP_OLT.ProvisionedONU.\(n).OnuID"] = onu.0
            olt["Device.WUSP_OLT.ProvisionedONU.\(n).LineID"] = n % 2 == 0 ? "20" : "10"
            olt["Device.WUSP_OLT.ProvisionedONU.\(n).Desc"] = ["Bakery", "Clinic", "Garage", "School", "Library", "Cafe"][i]
        }

        // An ONU at a customer site (the Fiber tab, ONU, with writable Wi-Fi).
        var onu = system("ZTE", "F670L", "V9.0.11P2N1", uptime: 604_800, cpu: 12, memTotal: 262_144, memFree: 120_000)
        for (k, v) in [
            "Device.WUSP_ONU.Status": "ok", "Device.WUSP_ONU.LinkStatus": "up", "Device.WUSP_ONU.RxPower": "-19.2",
            "Device.WUSP_ONU.TxPower": "2.1", "Device.WUSP_ONU.SerialNumber": "ZTEG1234ABCD",
            "Device.WUSP_ONU.SupportedOperations": "Reboot,FactoryRestore,Network.WLAN.KickStation",
            "Device.WUSP_ONU.Network.Radio.1.Band": "2.4GHz", "Device.WUSP_ONU.Network.Radio.1.Enable": "true",
            "Device.WUSP_ONU.Network.Radio.1.Channel": "6", "Device.WUSP_ONU.Network.Radio.1.Writable": "Enable,Channel",
            "Device.WUSP_ONU.Network.Radio.1.SSIDWritable": "Name,Passphrase",
            "Device.WUSP_ONU.Network.Radio.2.Band": "5GHz", "Device.WUSP_ONU.Network.Radio.2.Enable": "true",
            "Device.WUSP_ONU.Network.Radio.2.Channel": "44", "Device.WUSP_ONU.Network.Radio.2.Writable": "Enable,Channel",
            "Device.WUSP_ONU.Network.Radio.2.SSIDWritable": "Name,Passphrase",
            "Device.WUSP_ONU.Network.SSID.1.Name": "Bakery-Guest", "Device.WUSP_ONU.Network.SSID.1.Radio": "1",
            "Device.WUSP_ONU.Network.SSID.1.Interface": "wlan0", "Device.WUSP_ONU.Network.SSID.1.AuthMode": "WPA2PSK",
            "Device.WUSP_ONU.Network.SSID.2.Name": "Bakery", "Device.WUSP_ONU.Network.SSID.2.Radio": "2",
            "Device.WUSP_ONU.Network.SSID.2.Interface": "wlan1", "Device.WUSP_ONU.Network.SSID.2.AuthMode": "WPA2PSK",
            "Device.WUSP_ONU.Network.Route.1.Destination": "10.20.0.0", "Device.WUSP_ONU.Network.Route.1.Gateway": "192.168.1.1",
            "Device.WUSP_ONU.Network.Firewall.Rule.1.Chain": "INPUT", "Device.WUSP_ONU.Network.Firewall.Rule.1.Type": "rule",
            "Device.WUSP_ONU.Network.Firewall.Rule.1.Raw": "-A INPUT -p tcp --dport 23 -j DROP",
            "Device.WUSP_ONU.Network.Firewall.Rule.2.Type": "policy", "Device.WUSP_ONU.Network.Firewall.Rule.2.Raw": "-P INPUT ACCEPT",
            "Device.WUSP_ONU.Network.WAN.1.Name": "INTERNET", "Device.WUSP_ONU.Network.WAN.1.VLANID": "35",
        ] { onu[k] = v }

        // An OpenWrt mesh gateway: EasyMesh controller and WantasticMesh root.
        var mesh = system("GL.iNet", "GL-MT6000", "OpenWrt 23.05.4", uptime: 950_400, cpu: 9, memTotal: 1_048_576, memFree: 640_000)
        for (k, v) in [
            "Device.WUSP_MeshTelemetry.EasyMesh.1.Role": "controller",
            "Device.WUSP_MeshTelemetry.EasyMesh.1.Implementation": "device.ubus",
            "Device.WUSP_MeshTelemetry.EasyMesh.1.Writable": "true",
            "Device.WUSP_MeshTelemetry.EasyMesh.1.SupportedOperations": "ApplyTopology,RemoveStation,RefreshTopology",
            "Device.WUSP_MeshTelemetry.NodeNumberOfEntries": "3",
            "Device.WUSP_MeshTelemetry.Node.1.Hostname": "mesh-gw", "Device.WUSP_MeshTelemetry.Node.1.MACAddress": "94:83:C4:00:00:01",
            "Device.WUSP_MeshTelemetry.Node.1.HopCount": "0",
            "Device.WUSP_MeshTelemetry.Node.2.Hostname": "upstairs", "Device.WUSP_MeshTelemetry.Node.2.MACAddress": "94:83:C4:00:00:02",
            "Device.WUSP_MeshTelemetry.Node.2.ParentMACAddress": "94:83:C4:00:00:01", "Device.WUSP_MeshTelemetry.Node.2.HopCount": "1",
            "Device.WUSP_MeshTelemetry.Node.3.Hostname": "garden", "Device.WUSP_MeshTelemetry.Node.3.MACAddress": "94:83:C4:00:00:03",
            "Device.WUSP_MeshTelemetry.Node.3.ParentMACAddress": "94:83:C4:00:00:02", "Device.WUSP_MeshTelemetry.Node.3.HopCount": "2",
            "Device.WUSP_WantasticMesh.Installed": "true", "Device.WUSP_WantasticMesh.Enable": "true",
            "Device.WUSP_WantasticMesh.Status": "running", "Device.WUSP_WantasticMesh.Role": "root",
            "Device.WUSP_WantasticMesh.NodeID": "mesh-gw", "Device.WUSP_WantasticMesh.NodeNumberOfEntries": "3",
            "Device.WUSP_WantasticMesh.Node.1.ID": "mesh-gw", "Device.WUSP_WantasticMesh.Node.1.Self": "true",
            "Device.WUSP_WantasticMesh.Node.2.ID": "upstairs", "Device.WUSP_WantasticMesh.Node.2.RTT": "1500",
            "Device.WUSP_WantasticMesh.Node.2.Age": "5", "Device.WUSP_WantasticMesh.Node.2.ReportAge": "5",
            "Device.WUSP_WantasticMesh.Node.3.ID": "garden", "Device.WUSP_WantasticMesh.Node.3.RTT": "4200",
            "Device.WUSP_WantasticMesh.Node.3.Age": "8", "Device.WUSP_WantasticMesh.Node.3.ReportAge": "8",
        ] { mesh[k] = v }

        return [peerKey(1): linux, peerKey(3): router, peerKey(4): linux,
                peerKey(5): mac, peerKey(7): windows, peerKey(8): cpe,
                peerKey(9): olt, peerKey(10): onu, peerKey(11): mesh]
    }()
}
#endif
