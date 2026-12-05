import Foundation

// The device page's read-only models, each read from the one stored
// snapshot (MAC_MAIN_WINDOW.md section 5.3): a tab switch makes no call.
// Absent values stay nil, and the views show "—" for them, never 0.

// MARK: - Overview

public struct DeviceSystem: Sendable, Equatable {
    public var manufacturer: String?
    public var model: String?
    public var productClass: String?
    public var softwareVersion: String?
    public var hardwareVersion: String?
    public var serialNumber: String?
    public var hostname: String?
    public var uptimeSeconds: Int?
    public var cpuPercent: Double?
    public var memoryTotalKB: Int64?
    public var memoryFreeKB: Int64?
    public var volumes: [Volume] = []
    public var speedTest: SpeedTest?
    public var location: Location?
    /// The warmest enabled sensor (TR-181 TemperatureStatus), °C.
    public var temperatureC: Double?

    public struct Volume: Sendable, Equatable, Identifiable {
        public var id: String { mountPoint }
        public var mountPoint: String
        public var totalKB: Int64
        public var usedKB: Int64
        public var fraction: Double { totalKB > 0 ? min(1, max(0, Double(usedKB) / Double(totalKB))) : 0 }
    }

    /// The agent's own daily speed test (`WUSP_NetworkTelemetry`): read
    /// only; nothing here starts a test.
    public struct SpeedTest: Sendable, Equatable {
        public var downloadBps: Double?
        public var uploadBps: Double?
        public var latencyMs: Double?
        public var observedAt: Date?
        public var server: String?
    }

    public struct Location: Sendable, Equatable {
        public var latitude: Double
        public var longitude: Double
        public var source: String
    }

    public var memoryUsedFraction: Double? {
        guard let total = memoryTotalKB, let free = memoryFreeKB, total > 0 else { return nil }
        return min(1, max(0, Double(total - free) / Double(total)))
    }

    public static func from(_ s: WUSPSnapshot) -> DeviceSystem {
        let d = "Device.DeviceInfo."
        var sys = DeviceSystem()
        sys.manufacturer = s.string(d + "Manufacturer")
        sys.model = s.string(d + "ModelName") ?? s.string(d + "ModelNumber")
        sys.productClass = s.string(d + "ProductClass")
        sys.softwareVersion = s.string(d + "SoftwareVersion")
        sys.hardwareVersion = s.string(d + "HardwareVersion")
        sys.serialNumber = s.string(d + "SerialNumber")
        sys.hostname = s.string(d + "HostName") ?? s.string(d + "FriendlyName")
        sys.uptimeSeconds = s.int(d + "UpTime")
        sys.cpuPercent = s.double(d + "ProcessStatus.CPUUsage")
        sys.memoryTotalKB = s.int64(d + "MemoryStatus.Total")
        sys.memoryFreeKB = s.int64(d + "MemoryStatus.Free")
        let ts = d + "TemperatureStatus.TemperatureSensor."
        let temps = s.instances(ts).compactMap { i -> Double? in
            let p = ts + "\(i)."
            if s.string(p + "Enable") == "false" { return nil }
            guard let v = s.double(p + "Value"), v > -40, v < 150 else { return nil }
            return v
        }
        sys.temperatureC = temps.max()
        let st = "Device.WUSP_Storage.Volume."
        sys.volumes = s.instances(st).compactMap { i in
            let p = st + "\(i)."
            guard let total = s.int64(p + "TotalKB"), total > 0 else { return nil }
            let used = s.int64(p + "UsedKB") ?? max(0, total - (s.int64(p + "AvailableKB") ?? total))
            return Volume(mountPoint: s.string(p + "MountPoint") ?? "/", totalKB: total, usedKB: used)
        }
        let t = "Device.WUSP_NetworkTelemetry.SpeedTest."
        if s.double(t + "DownloadBps") != nil || s.double(t + "UploadBps") != nil {
            sys.speedTest = SpeedTest(downloadBps: s.double(t + "DownloadBps"), uploadBps: s.double(t + "UploadBps"),
                                      latencyMs: s.double(t + "LatencyMilliseconds"),
                                      observedAt: s.date(t + "ObservedAt") ?? s.date(t + "LastAttemptAt"),
                                      server: s.string(t + "ServerName"))
        }
        // GNSS first (a fix from the device itself), else nothing: the IP
        // location is the hub's, shown from the console peer.
        for i in s.instances("Device.WUSP_GNSS.Receiver.") {
            let p = "Device.WUSP_GNSS.Receiver.\(i)."
            if let lat = s.double(p + "Latitude"), let lon = s.double(p + "Longitude"), lat != 0 || lon != 0 {
                sys.location = Location(latitude: lat, longitude: lon, source: "GNSS")
                break
            }
        }
        return sys
    }
}

// MARK: - Interfaces

public struct DeviceInterface: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: String
    public var status: String?
    public var enabled: Bool?
    public var ipv4: [String] = []
    public var ipv6: [String] = []
    public var mac: String?
    public var speedMbps: Int?
    public var rxBytes: Int64?
    public var txBytes: Int64?
    /// Current rates from `WUSP_TrafficTelemetry`, bits per second.
    public var rxRate: Double?
    public var txRate: Double?

    public var isUp: Bool? {
        guard let status else { return enabled }
        return status.lowercased() == "up"
    }

    /// IP interfaces (addresses, counters), each joined with its Ethernet
    /// link (MAC, speed) by name, and the traffic telemetry's current rates.
    public static func list(_ s: WUSPSnapshot) -> [DeviceInterface] {
        var rows: [DeviceInterface] = []
        var byName: [String: Int] = [:]
        for i in s.instances("Device.IP.Interface.") {
            let p = "Device.IP.Interface.\(i)."
            let name = s.string(p + "Name") ?? s.string(p + "Alias") ?? "IP \(i)"
            var row = DeviceInterface(id: p, name: name, kind: s.string(p + "Type") ?? "IP")
            row.status = s.string(p + "Status")
            row.enabled = s.bool(p + "Enable")
            row.ipv4 = s.instances(p + "IPv4Address.").compactMap { s.string(p + "IPv4Address.\($0).IPAddress") }
            row.ipv6 = s.instances(p + "IPv6Address.").compactMap { s.string(p + "IPv6Address.\($0).IPAddress") }
                .filter { !$0.lowercased().hasPrefix("fe80") }
            row.rxBytes = s.int64(p + "Stats.BytesReceived")
            row.txBytes = s.int64(p + "Stats.BytesSent")
            byName[name] = rows.count
            rows.append(row)
        }
        for i in s.instances("Device.Ethernet.Interface.") {
            let p = "Device.Ethernet.Interface.\(i)."
            let name = s.string(p + "Name") ?? "eth\(i)"
            let mac = s.string(p + "MACAddress")
            let speed = s.int(p + "CurrentBitRate") ?? s.int(p + "MaxBitRate")
            if let j = byName[name] {
                rows[j].mac = rows[j].mac ?? mac
                rows[j].speedMbps = rows[j].speedMbps ?? speed.flatMap { $0 > 0 ? $0 : nil }
                if rows[j].status == nil { rows[j].status = s.string(p + "Status") }
            } else {
                var row = DeviceInterface(id: p, name: name, kind: "Ethernet")
                row.status = s.string(p + "Status")
                row.enabled = s.bool(p + "Enable")
                row.mac = mac
                row.speedMbps = speed.flatMap { $0 > 0 ? $0 : nil }
                row.rxBytes = s.int64(p + "Stats.BytesReceived")
                row.txBytes = s.int64(p + "Stats.BytesSent")
                byName[name] = rows.count
                rows.append(row)
            }
        }
        let t = "Device.WUSP_TrafficTelemetry.Interface."
        for i in s.instances(t) {
            let p = t + "\(i)."
            guard let name = s.string(p + "Name"), let j = byName[name] else { continue }
            rows[j].rxRate = s.double(p + "RxRate")
            rows[j].txRate = s.double(p + "TxRate")
            if rows[j].speedMbps == nil { rows[j].speedMbps = s.int(p + "LinkSpeed").flatMap { $0 > 0 ? $0 : nil } }
        }
        return rows
    }
}

// MARK: - Wi-Fi

public struct WiFiRadio: Sendable, Equatable, Identifiable {
    public var id: Int
    public var name: String
    public var band: String?
    public var channel: Int?
    public var bandwidth: String?
    public var standards: String?
    public var txPower: String?
    public var noise: Int?
    public var utilisation: Double?
    public var stations: Int?
    public var status: String?
    public var enabled: Bool?
    public var autoChannel: Bool?
}

public struct WiFiSSID: Sendable, Equatable, Identifiable {
    public var id: Int
    public var ssid: String
    public var bssid: String?
    public var status: String?
    public var enabled: Bool?
    public var radio: String?
    public var hidden: Bool?
}

public struct WiFiStation: Sendable, Equatable, Identifiable {
    public var id: String
    public var accessPoint: Int
    public var ssid: String?
    public var mac: String
    public var signal: Int?
    public var snr: Int?
    public var downRateKbps: Int?
    public var upRateKbps: Int?
    public var standard: String?
    public var active: Bool?
    public var rxBytes: Int64?
    public var txBytes: Int64?
    public var retransmissions: Int?

    /// 0–4 bars from the signal in dBm (−50 or better is full).
    public var bars: Int? {
        guard let signal else { return nil }
        switch signal {
        case ..<(-85): return 0
        case ..<(-75): return 1
        case ..<(-67): return 2
        case ..<(-55): return 3
        default: return 4
        }
    }
}

public struct WiFiState: Sendable, Equatable {
    public var radios: [WiFiRadio] = []
    public var ssids: [WiFiSSID] = []
    public var stations: [WiFiStation] = []

    public var isEmpty: Bool { radios.isEmpty && ssids.isEmpty }

    public static func from(_ s: WUSPSnapshot) -> WiFiState {
        var state = WiFiState()
        let tele = "Device.WUSP_WiFiTelemetry.Radio."
        var teleByRef: [String: String] = [:]
        for i in s.instances(tele) {
            let p = tele + "\(i)."
            if let ref = s.string(p + "RadioReference") { teleByRef[ref.hasSuffix(".") ? ref : ref + "."] = p }
        }
        for i in s.instances("Device.WiFi.Radio.") {
            let p = "Device.WiFi.Radio.\(i)."
            let t = teleByRef[p] ?? (s.has(tele + "\(i).") ? tele + "\(i)." : nil)
            var radio = WiFiRadio(id: i, name: s.string(p + "Name") ?? "Radio \(i)")
            radio.band = s.string(p + "OperatingFrequencyBand")
            radio.channel = s.int(p + "Channel")
            radio.bandwidth = s.string(p + "CurrentOperatingChannelBandwidth") ?? s.string(p + "OperatingChannelBandwidth")
            radio.standards = s.string(p + "OperatingStandards")
            radio.txPower = s.string(p + "TransmitPower").map { $0 + (Int($0) != nil && Int($0)! > 0 && Int($0)! <= 100 ? " %" : "") }
            radio.noise = s.int(p + "Stats.Noise")
            radio.status = s.string(p + "Status")
            radio.enabled = s.bool(p + "Enable")
            radio.autoChannel = s.bool(p + "AutoChannelEnable")
            if let t {
                radio.utilisation = s.double(t + "ChannelUtilization")
                radio.stations = s.int(t + "StationCount")
                radio.noise = radio.noise ?? s.int(t + "Noise")
                if radio.txPower == nil, let dbm = s.string(t + "TransmitPower") { radio.txPower = dbm + " dBm" }
            }
            state.radios.append(radio)
        }
        var ssidNames: [Int: String] = [:]
        for i in s.instances("Device.WiFi.SSID.") {
            let p = "Device.WiFi.SSID.\(i)."
            let name = s.string(p + "SSID") ?? s.string(p + "Name") ?? "SSID \(i)"
            ssidNames[i] = name
            var row = WiFiSSID(id: i, ssid: name)
            row.bssid = s.string(p + "BSSID") ?? s.string(p + "MACAddress")
            row.status = s.string(p + "Status")
            row.enabled = s.bool(p + "Enable")
            if let lower = s.string(p + "LowerLayers"), let n = lower.split(separator: ".").last(where: { Int($0) != nil }) {
                row.radio = state.radios.first { $0.id == Int(n) }?.name
            }
            state.ssids.append(row)
        }
        for ap in s.instances("Device.WiFi.AccessPoint.") {
            let a = "Device.WiFi.AccessPoint.\(ap)."
            var ssid: String?
            if let ref = s.string(a + "SSIDReference"), let n = ref.split(separator: ".").last(where: { Int($0) != nil }),
               let idx = Int(n) {
                ssid = ssidNames[idx]
                if let advertised = s.bool(a + "SSIDAdvertisementEnabled"),
                   let k = state.ssids.firstIndex(where: { $0.id == idx }) {
                    state.ssids[k].hidden = !advertised
                }
            }
            for j in s.instances(a + "AssociatedDevice.") {
                let p = a + "AssociatedDevice.\(j)."
                guard let mac = s.string(p + "MACAddress") else { continue }
                var st = WiFiStation(id: p, accessPoint: ap, ssid: ssid, mac: mac)
                st.signal = s.int(p + "SignalStrength")
                st.snr = s.int(p + "SNR")
                st.downRateKbps = s.int(p + "LastDataDownlinkRate")
                st.upRateKbps = s.int(p + "LastDataUplinkRate")
                st.standard = s.string(p + "OperatingStandard")
                st.active = s.bool(p + "Active")
                st.rxBytes = s.int64(p + "Stats.BytesReceived")
                st.txBytes = s.int64(p + "Stats.BytesSent")
                st.retransmissions = s.int(p + "Retransmissions")
                state.stations.append(st)
            }
        }
        return state
    }
}

// MARK: - Cellular

public struct CellularCarrier: Sendable, Equatable, Identifiable {
    public var id: Int
    public var role: String?
    public var rat: String?
    public var band: String?
    public var pci: Int?
    public var rsrp: Double?
    public var rsrq: Double?
    public var sinr: Double?
}

public struct CellularModem: Sendable, Equatable, Identifiable {
    public var id: Int
    public var name: String
    public var status: String?
    public var technology: String?
    public var networkOperator: String?
    public var band: String?
    public var cellID: String?
    public var rsrp: Double?
    public var rsrq: Double?
    public var sinr: Double?
    public var rssi: Double?
    public var imei: String?
    public var manufacturer: String?
    public var model: String?
    public var apn: String?
    public var ipv4: String?
    public var temperatureC: Double?
    public var rxBytes: Int64?
    public var txBytes: Int64?
    public var carriers: [CellularCarrier] = []

    /// 0–4 bars from RSRP (LTE/NR reference: −80 dBm or better is full).
    public var bars: Int? {
        guard let rsrp else { return nil }
        switch rsrp {
        case ..<(-115): return 0
        case ..<(-105): return 1
        case ..<(-95): return 2
        case ..<(-85): return 3
        default: return 4
        }
    }
}

public struct CellularState: Sendable, Equatable {
    public var modems: [CellularModem] = []
    public var gnss: DeviceSystem.Location?

    public var isEmpty: Bool { modems.isEmpty }

    public static func from(_ s: WUSPSnapshot) -> CellularState {
        var state = CellularState()
        let tele = "Device.WUSP_CellularTelemetry.Interface."
        var apn: String?
        for i in s.instances("Device.Cellular.AccessPoint.") {
            if let value = s.string("Device.Cellular.AccessPoint.\(i).APN") { apn = value; break }
        }
        for i in s.instances("Device.Cellular.Interface.") {
            let p = "Device.Cellular.Interface.\(i)."
            var m = CellularModem(id: i, name: s.string(p + "Name") ?? "Modem \(i)")
            m.status = s.string(p + "Status")
            m.technology = s.string(p + "CurrentAccessTechnology")
            m.networkOperator = s.string(p + "NetworkInUse") ?? s.string(p + "RegisteredNetwork")
            m.rsrp = s.double(p + "RSRP")
            m.rsrq = s.double(p + "RSRQ")
            m.sinr = s.double(p + "SINR")
            m.rssi = s.double(p + "RSSI")
            m.imei = s.string(p + "IMEI")
            m.apn = apn
            m.rxBytes = s.int64(p + "Stats.BytesReceived")
            m.txBytes = s.int64(p + "Stats.BytesSent")
            let t = tele + "\(i)."
            if s.has(t) {
                m.band = s.string(t + "Band")
                m.cellID = s.string(t + "CellID")
                m.manufacturer = s.string(t + "Manufacturer")
                m.model = s.string(t + "Model")
                m.ipv4 = s.string(t + "IPv4Address")
                m.temperatureC = s.double(t + "TemperatureC")
                if m.technology == nil { m.technology = s.string(t + "NRMode") ?? s.string(t + "Protocol") }
                m.carriers = s.instances(t + "Carrier.").map { c in
                    let q = t + "Carrier.\(c)."
                    return CellularCarrier(id: c, role: s.string(q + "Role"), rat: s.string(q + "RAT"),
                                           band: s.string(q + "Band"), pci: s.int(q + "PCI"), rsrp: s.double(q + "RSRP"),
                                           rsrq: s.double(q + "RSRQ"), sinr: s.double(q + "SINR"))
                }
                if m.rsrp == nil { m.rsrp = m.carriers.first?.rsrp }
                if m.rsrq == nil { m.rsrq = m.carriers.first?.rsrq }
                if m.sinr == nil { m.sinr = m.carriers.first?.sinr }
            }
            state.modems.append(m)
        }
        state.gnss = DeviceSystem.from(s).location
        return state
    }
}

// MARK: - Phase 1b read-only tables

public struct LanNeighbor: Sendable, Equatable, Identifiable {
    public var id: String
    public var ipv4: String?
    public var ipv6: String?
    public var mac: String?
    public var vendor: String?
    public var hostname: String?
    public var interface: String?
    public var reachable: Bool?
    public var isGateway: Bool
    public var lastSeen: Date?

    public static func list(_ s: WUSPSnapshot) -> [LanNeighbor] {
        let n = "Device.WUSP_Neighbors.Neighbor."
        return s.instances(n).map { i in
            let p = n + "\(i)."
            return LanNeighbor(id: p, ipv4: s.string(p + "IPv4Address"),
                               ipv6: s.string(p + "IPv6Addresses")?.split(separator: ",").first.map(String.init),
                               mac: s.string(p + "MACAddress"), vendor: s.string(p + "Vendor"),
                               hostname: s.string(p + "HostName"), interface: s.string(p + "Interface"),
                               reachable: s.bool(p + "Reachable"), isGateway: s.bool(p + "IsGateway") ?? false,
                               lastSeen: s.date(p + "LastSeenTime"))
        }
    }
}

public struct OSAccount: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    public var fullName: String?
    public var administrator: Bool
    public var enabled: Bool
    public var loggedIn: Bool
    public var sessionType: String?
    public var accountType: String?
    public var hidden: Bool
    public var lastLogon: Date?
}

public struct OSSession: Sendable, Equatable, Identifiable {
    public var id: String
    public var account: String
    public var type: String?
    public var state: String?
    public var client: String?
    public var loginTime: Date?
}

public struct OSUsersState: Sendable, Equatable {
    public var platform: String?
    public var status: String?
    public var accounts: [OSAccount] = []
    public var sessions: [OSSession] = []
    /// Account management switched on (`Enable`).
    public var enabled = false
    /// The account the agent runs as: never offered an action.
    public var agentAccount = ""
    /// The Operate commands the device accepts (`SupportedOperations`).
    public var operations: [String] = []
    public var loggedInCount = 0
    public var reportedAdministrators = 0

    public var isPresent: Bool { !accounts.isEmpty || !sessions.isEmpty }
    public var live: Bool { status == "ok" }

    /// The web's `operationOffered`: a device that lists nothing is an
    /// older agent, and every privileged command is then unavailable.
    public func offers(_ op: String) -> Bool { operations.contains(op) }

    /// Enabled administrators, counted from the rows when there are rows.
    public var administratorCount: Int {
        accounts.isEmpty ? reportedAdministrators : accounts.filter { $0.administrator && $0.enabled }.count
    }

    /// The web's `actionBlocked`: why an action on this account is refused
    /// here ("disabled", "self", "system", "lastAdmin"), nil when allowed.
    public func blocked(_ a: OSAccount, _ op: String) -> String? {
        if !enabled { return "disabled" }
        let agent = agentAccount.trimmingCharacters(in: .whitespaces).lowercased()
        if !agent.isEmpty && a.name.trimmingCharacters(in: .whitespaces).lowercased() == agent { return "self" }
        if a.accountType == "system" { return "system" }
        let removes = ["DisableUser", "DeleteUser", "RevokeAdministrator"].contains(op)
        if removes && a.administrator && a.enabled && administratorCount <= 1 { return "lastAdmin" }
        return nil
    }

    /// The word deleting an account asks to be typed.
    public static let deleteWord = "DELETE"

    public static func from(_ s: WUSPSnapshot) -> OSUsersState {
        let r = "Device.WUSP_OSUsers."
        var state = OSUsersState(platform: s.string(r + "Platform"), status: s.string(r + "Status"))
        state.enabled = s.bool(r + "Enable") ?? false
        state.agentAccount = s.string(r + "AgentAccount") ?? ""
        state.operations = WUSPTable.list(s.string(r + "SupportedOperations"))
        state.loggedInCount = s.int(r + "LoggedInCount") ?? 0
        state.reportedAdministrators = s.int(r + "AdministratorCount") ?? 0
        state.accounts = s.instances(r + "User.").compactMap { i in
            let p = r + "User.\(i)."
            guard let name = s.string(p + "Name") else { return nil }
            return OSAccount(name: name, fullName: s.string(p + "FullName"), administrator: s.bool(p + "Administrator") ?? false,
                             enabled: s.bool(p + "Enabled") ?? true, loggedIn: s.bool(p + "LoggedIn") ?? false,
                             sessionType: s.string(p + "SessionType"), accountType: s.string(p + "AccountType"),
                             hidden: s.bool(p + "Hidden") ?? false, lastLogon: s.date(p + "LastLogonTime"))
        }
        state.sessions = s.instances(r + "Session.").compactMap { i in
            let p = r + "Session.\(i)."
            guard let account = s.string(p + "Account") else { return nil }
            return OSSession(id: s.string(p + "SessionID") ?? p, account: account, type: s.string(p + "Type"),
                             state: s.string(p + "State"),
                             client: s.string(p + "ClientName") ?? s.string(p + "ClientAddress"),
                             loginTime: s.date(p + "LoginTime"))
        }
        return state
    }
}

public struct RouteRow: Sendable, Equatable, Identifiable {
    public var id: String
    public var destination: String
    public var gateway: String?
    public var interface: String?
    public var metric: Int?
    public var origin: String?
    public var enabled: Bool?

    public static func list(_ s: WUSPSnapshot) -> [RouteRow] {
        var rows: [RouteRow] = []
        for r in s.instances("Device.Routing.Router.") {
            let base = "Device.Routing.Router.\(r)."
            for i in s.instances(base + "IPv4Forwarding.") {
                let p = base + "IPv4Forwarding.\(i)."
                let ip = s.string(p + "DestIPAddress") ?? "0.0.0.0"
                let mask = s.string(p + "DestSubnetMask")
                rows.append(RouteRow(id: p, destination: mask.map { "\(ip)/\(Self.prefixLength($0))" } ?? ip,
                                     gateway: s.string(p + "GatewayIPAddress"), interface: s.string(p + "Interface"),
                                     metric: s.int(p + "ForwardingMetric"), origin: s.string(p + "Origin"),
                                     enabled: s.bool(p + "Enable")))
            }
            for i in s.instances(base + "IPv6Forwarding.") {
                let p = base + "IPv6Forwarding.\(i)."
                rows.append(RouteRow(id: p, destination: s.string(p + "DestIPPrefix") ?? "::/0",
                                     gateway: s.string(p + "NextHop"), interface: s.string(p + "Interface"),
                                     metric: s.int(p + "ForwardingMetric"), origin: s.string(p + "Origin"),
                                     enabled: s.bool(p + "Enable")))
            }
        }
        return rows
    }

    /// "255.255.255.0" → 24.
    static func prefixLength(_ mask: String) -> Int {
        mask.split(separator: ".").compactMap { UInt8($0) }.reduce(0) { $0 + $1.nonzeroBitCount }
    }
}

public struct FirewallState: Sendable, Equatable {
    public var enabled: Bool?
    public var type: String?
    public var config: String?
    public var natEnabled: Bool?
    public var portMappings: Int

    public var isPresent: Bool { enabled != nil || type != nil || natEnabled != nil }

    public static func from(_ s: WUSPSnapshot) -> FirewallState {
        FirewallState(enabled: s.bool("Device.Firewall.Enable"), type: s.string("Device.Firewall.Type"),
                      config: s.string("Device.Firewall.Config"),
                      natEnabled: s.instances("Device.NAT.InterfaceSetting.").contains {
                          s.bool("Device.NAT.InterfaceSetting.\($0).Enable") == true
                      } ? true : (s.has("Device.NAT.") ? false : nil),
                      portMappings: s.instances("Device.NAT.PortMapping.").count)
    }
}

public struct DNSState: Sendable, Equatable {
    public struct Lease: Sendable, Equatable, Identifiable {
        public var id: String
        public var ip: String
        public var mac: String?
        public var hostname: String?
    }

    public var servers: [String] = []
    public var leases: [Lease] = []

    public var isPresent: Bool { !servers.isEmpty || !leases.isEmpty }

    public static func from(_ s: WUSPSnapshot) -> DNSState {
        var state = DNSState()
        for i in s.instances("Device.DNS.Client.Server.") {
            if let ip = s.string("Device.DNS.Client.Server.\(i).DNSServer") { state.servers.append(ip) }
        }
        for pool in s.instances("Device.DHCPv4.Server.Pool.") {
            let base = "Device.DHCPv4.Server.Pool.\(pool).Client."
            for c in s.instances(base) {
                let p = base + "\(c)."
                let mac = s.string(p + "Chaddr")
                for a in s.instances(p + "IPv4Address.") {
                    if let ip = s.string(p + "IPv4Address.\(a).IPAddress") {
                        state.leases.append(Lease(id: p + "\(a)", ip: ip, mac: mac,
                                                  hostname: s.string(p + "Option.12.Value")))
                    }
                }
            }
        }
        return state
    }
}
