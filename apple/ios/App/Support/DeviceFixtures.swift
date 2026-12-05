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
        return WUSPDeviceState(peerID: publicKey, lastSyncAt: Date().addingTimeInterval(-240),
                               snapshot: WUSPSnapshot(values: values))
    }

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

        return [peerKey(1): linux, peerKey(3): router, peerKey(4): linux,
                peerKey(5): mac, peerKey(7): windows, peerKey(8): cpe]
    }()
}
#endif
