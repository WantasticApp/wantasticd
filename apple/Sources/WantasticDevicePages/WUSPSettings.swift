import Foundation

// The WUSP Settings tab's editable cards, ported from the web console's
// lib/wuspSettings.ts and the Settings*.svelte cards: the device clock, DHCP
// pools, DNS (TR-181 and the agent's WUSP_DNS control), the exit node,
// Wi-Fi radios and SSIDs, firewall rules, cellular modem controls, OS user
// actions, and reboot / factory reset. Each control carries the TR-181 path
// it writes and whether the device reports that path writable; the views
// show a write control only when it is.

public struct TimeClientControl: Sendable, Equatable {
    public var serversPath: String
    public var servers: [String]
    public var enabled: Bool?
    public var status: String?
    public var serversWritable: Bool
    public var enablePath: String
    public var enableWritable: Bool
}

public struct DhcpPoolControl: Sendable, Equatable, Identifiable {
    public var id: Int
    public var enablePath: String
    public var leasePath: String
    public var enabled: Bool?
    public var status: String?
    public var interfaceRef: String?
    public var minAddress: String?
    public var maxAddress: String?
    public var leaseSeconds: String
    public var enableWritable: Bool
    public var leaseWritable: Bool
}

public struct DnsServerControl: Sendable, Equatable, Identifiable {
    public var id: Int
    public var path: String
    public var address: String
    public var type: String?
    public var status: String?
    public var writable: Bool
}

/// Device.WUSP_DNS: the agent's own resolver control (automatic or a
/// manual list of up to four servers).
public struct AgentDNSControl: Sendable, Equatable {
    public static let prefix = "Device.WUSP_DNS."
    public static let maxServers = 4
    public var supported: Bool
    public var manual: Bool
    public var servers: [String]
    public var effective: [String]
    public var serversPath: String { Self.prefix + "Servers" }
}

/// Device.WUSP_ExitNode: offer this device as an exit node, or use one.
public struct ExitNodeControl: Sendable, Equatable {
    public static let prefix = "Device.WUSP_ExitNode."
    public struct Candidate: Sendable, Equatable, Identifiable {
        public var id: String { ip }
        public var ip: String
        public var hostname: String?
        public var offers: String?
        public var online: Bool
        public var path: String?
    }
    public var offerSupported: Bool
    public var useSupported: Bool
    public var offering: Bool
    public var offerError: String?
    public var activeUsers: Int
    public var using: String
    public var useState: String
    public var useHostname: String?
    public var usePath: String?
    public var useReason: String?
    public var candidates: [Candidate]
    public var offerPath: String { Self.prefix + "Offer" }
    public var usePathKey: String { Self.prefix + "Use" }
}

public struct WiFiRadioControl: Sendable, Equatable, Identifiable {
    public var id: Int
    public var base: String
    public var name: String
    public var status: String?
    public var enabled: Bool?
    public var band: String?
    public var channel: String
    public var possibleChannels: [String]
    public var bandwidth: String
    public var bandwidthOptions: [String]
    public var autoChannel: Bool?
    public var standards: String
    public var supportedStandards: [String]
    public var transmitPower: String
    public var transmitPowerOptions: [String]
    public var writable: Set<String>

    public func path(_ leaf: String) -> String { base + leaf }
    public func canWrite(_ leaf: String) -> Bool { writable.contains(leaf) }
}

public struct WiFiSSIDControl: Sendable, Equatable, Identifiable {
    public var id: Int
    public var name: String
    public var ssid: String
    public var status: String?
    public var enabled: Bool?
    public var bssid: String?
    public var stations: Int?
    public var enablePath: String
    public var ssidPath: String
    public var broadcast: Bool?
    public var broadcastPath: String
    public var enableWritable: Bool
    public var ssidWritable: Bool
    public var broadcastWritable: Bool
}

public struct FirewallRuleControl: Sendable, Equatable, Identifiable {
    public var id: String { base }
    public var chainIndex: Int
    public var index: Int
    public var base: String
    public var enabled: Bool
    public var description: String?
    public var target: String
    public var proto: String
    public var source: String
    public var destination: String
    public var sourcePort: String
    public var destinationPort: String

    /// The leaves the rule editor writes, as the web's LEAVES.
    public static let leaves = ["Target", "Protocol", "SourceIP", "DestIP", "SourcePort", "DestPort"]

    public func value(_ leaf: String) -> String {
        switch leaf {
        case "Target": return target
        case "Protocol": return proto
        case "SourceIP": return source
        case "DestIP": return destination
        case "SourcePort": return sourcePort
        default: return destinationPort
        }
    }
}

public struct FirewallChainControl: Sendable, Equatable, Identifiable {
    public var id: Int
    public var name: String
    public var rules: [FirewallRuleControl]
    public var addPath: String { "Device.Firewall.Chain.\(id).Rule." }
}

/// A new firewall rule (the web's FirewallRuleDraft).
public struct FirewallRuleDraft: Sendable, Equatable {
    public var target = "Accept"
    public var proto = "6"
    public var source = ""
    public var destination = ""
    public var destinationPort = ""
    /// Edited on existing rules only; a new rule leaves it to the device.
    public var sourcePort = ""
    public init() {}

    /// SendAdd's params: leaf names relative to the new rule.
    public var params: [WUSPParam] {
        var p = [WUSPParam("Target", target), WUSPParam("Protocol", proto)]
        if !source.isEmpty { p.append(WUSPParam("SourceIP", source)) }
        if !destination.isEmpty { p.append(WUSPParam("DestIP", destination)) }
        if !destinationPort.isEmpty { p.append(WUSPParam("DestPort", destinationPort)) }
        return p
    }
}

public struct SMSMessage: Sendable, Equatable, Identifiable {
    public var id: String
    public var storage: String
    public var index: String
    public var sender: String
    public var timestamp: String
    public var status: String
    public var body: String
}

public struct CellularControlCard: Sendable, Equatable, Identifiable {
    public var id: Int
    public var name: String
    public var controlBase: String
    public var modemPath: String
    public var functionality: String
    public var simSlot: String
    public var imeiOverride: String
    public var apnProfile: String
    public var apnPDPType: String
    public var apn: String
    public var operations: [String]
    public var lastCommandStatus: String?
    public var lastCommandOutput: String?
    public var sms: [SMSMessage]
    /// Writable TR-181 controls (interface Enable, the access point's APN fields).
    public var controls: [WUSPParam]

    public func supports(_ operation: String) -> Bool {
        if operations.contains(operation) { return true }
        // The web's hasCellularOperation fallbacks for agents that don't list operations.
        guard operations.isEmpty else { return false }
        switch operation {
        case "StartGNSS", "StopGNSS", "RefreshGNSS": return !modemPath.isEmpty
        case "ApplyAPN": return !apn.isEmpty || !modemPath.isEmpty
        case "SwitchSIM": return !simSlot.isEmpty || !modemPath.isEmpty
        case "SetFunctionality", "SetIMEI": return !modemPath.isEmpty || !controls.isEmpty
        default: return false
        }
    }
    public var supportsSMS: Bool { ["SendSMS", "ListSMS", "DeleteSMS"].contains { operations.contains($0) } }

    public func command(_ operation: String) -> String { controlBase + operation + "()" }
}

/// Everything the Settings tab edits, parsed once from the snapshot.
public struct WUSPSettings: Sendable, Equatable {
    public var time: TimeClientControl?
    public var dhcpPools: [DhcpPoolControl] = []
    public var dnsServers: [DnsServerControl] = []
    public var agentDNS: AgentDNSControl?
    public var exitNode: ExitNodeControl?
    public var radios: [WiFiRadioControl] = []
    public var ssids: [WiFiSSIDControl] = []
    public var firewall: [FirewallChainControl] = []
    public var cellular: [CellularControlCard] = []
    /// Device.WUSP_OSUsers.Enable is reported (account management on/off).
    public var osUsersEnable: Bool?
    public var osUsersEnableWritable = false
    /// Device.WUSP_Neighbors.Enable: LAN neighbour collection on/off.
    public var neighborsEnable: Bool?
    public var neighborsStatus: String?
    /// Reboot and factory reset: every agent has them.
    public var hasOperations = false

    public init() {}

    public var isEmpty: Bool {
        time == nil && dhcpPools.isEmpty && dnsServers.isEmpty && agentDNS == nil && exitNode == nil
            && radios.isEmpty && ssids.isEmpty && firewall.isEmpty && cellular.isEmpty && !hasOperations
            && neighborsEnable == nil
    }

    public static func from(_ s: WUSPSnapshot) -> WUSPSettings {
        var r = WUSPSettings()
        r.hasOperations = !s.isEmpty
        r.time = time(s)
        r.dhcpPools = s.instances("Device.DHCPv4.Server.Pool.").map { i in
            let b = "Device.DHCPv4.Server.Pool.\(i)."
            return DhcpPoolControl(id: i, enablePath: b + "Enable", leasePath: b + "LeaseTime", enabled: s.bool(b + "Enable"),
                                   status: s.string(b + "Status"), interfaceRef: s.string(b + "Interface"),
                                   minAddress: s.string(b + "MinAddress"), maxAddress: s.string(b + "MaxAddress"),
                                   leaseSeconds: s[b + "LeaseTime"] ?? "", enableWritable: s.isWritable(b + "Enable"),
                                   leaseWritable: s.isWritable(b + "LeaseTime"))
        }
        r.dnsServers = s.instances("Device.DNS.Client.Server.").map { i in
            let b = "Device.DNS.Client.Server.\(i)."
            return DnsServerControl(id: i, path: b + "DNSServer", address: s[b + "DNSServer"] ?? "", type: s.string(b + "Type"),
                                    status: s.string(b + "Status"), writable: s.isWritable(b + "DNSServer"))
        }
        let dp = AgentDNSControl.prefix
        if s[dp + "Supported"] != nil {
            r.agentDNS = AgentDNSControl(supported: s.string(dp + "Supported") == "true", manual: s.string(dp + "Mode") == "Manual",
                                         servers: list(s[dp + "Servers"]), effective: list(s[dp + "EffectiveServers"]))
        }
        r.exitNode = exitNode(s)
        r.radios = radios(s)
        r.ssids = ssids(s)
        r.firewall = firewall(s)
        r.cellular = cellular(s)
        let up = "Device.WUSP_OSUsers.Enable"
        r.osUsersEnable = s.bool(up)
        r.osUsersEnableWritable = s.isWritable(up)
        r.neighborsEnable = s.bool("Device.WUSP_Neighbors.Enable")
        r.neighborsStatus = s.string("Device.WUSP_Neighbors.StatusDetail") ?? s.string("Device.WUSP_Neighbors.Status")
        return r
    }

    /// A comma/space/semicolon separated list, trimmed and de-duplicated.
    public static func list(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        var seen = Set<String>()
        return raw.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace })
            .map { String($0) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func time(_ s: WUSPSnapshot) -> TimeClientControl? {
        let b = "Device.Time.Client.1."
        var servers = list(s[b + "Servers"])
        if servers.isEmpty { servers = (1...5).compactMap { s.string("Device.Time.NTPServer\($0)") } }
        let status = s.string(b + "Status") ?? s.string("Device.Time.Status")
        guard !servers.isEmpty || s.string("Device.Time.Status") != nil else { return nil }
        let clientEnable = s.isWritable(b + "Enable")
        return TimeClientControl(serversPath: b + "Servers", servers: servers,
                                 enabled: s.bool(b + "Enable") ?? s.bool("Device.Time.Enable"), status: status,
                                 serversWritable: s.isWritable(b + "Servers"),
                                 enablePath: clientEnable ? b + "Enable" : "Device.Time.Enable",
                                 enableWritable: clientEnable || s.isWritable("Device.Time.Enable"))
    }

    static func exitNode(_ s: WUSPSnapshot) -> ExitNodeControl? {
        let p = ExitNodeControl.prefix
        guard s[p + "Supported"] != nil else { return nil }
        let count = min(s.int(p + "CandidateNumberOfEntries") ?? 0, 64)
        var candidates: [ExitNodeControl.Candidate] = []
        if count > 0 {
            for i in 1...count {
                let row = p + "Candidate.\(i)."
                guard let ip = s.string(row + "IP") else { continue }
                candidates.append(.init(ip: ip, hostname: s.string(row + "Hostname"), offers: s.string(row + "Offers"),
                                        online: s.string(row + "Online") == "true", path: s.string(row + "Path")))
            }
        }
        return ExitNodeControl(offerSupported: s.string(p + "Supported") == "true",
                               useSupported: s.string(p + "ClientSupported") == "true",
                               offering: s.string(p + "Offer") == "true", offerError: s.string(p + "OfferError"),
                               activeUsers: s.int(p + "ActiveUsers") ?? 0, using: s.string(p + "Use") ?? "",
                               useState: s.string(p + "UseState") ?? "off", useHostname: s.string(p + "UseHostname"),
                               usePath: s.string(p + "UsePath"), useReason: s.string(p + "UseReason"),
                               candidates: candidates)
    }

    static func radios(_ s: WUSPSnapshot) -> [WiFiRadioControl] {
        s.instances("Device.WiFi.Radio.").map { i in
            let b = "Device.WiFi.Radio.\(i)."
            let leaves = ["Enable", "Channel", "OperatingChannelBandwidth", "AutoChannelEnable", "OperatingStandards", "TransmitPower"]
            let bandwidth = s[b + "OperatingChannelBandwidth"] ?? ""
            var bandwidths = list(s[b + "SupportedOperatingChannelBandwidths"])
            if !bandwidth.isEmpty, !bandwidths.contains(bandwidth) { bandwidths.insert(bandwidth, at: 0) }
            let power = s[b + "TransmitPower"] ?? ""
            var powers = list(s[b + "TransmitPowerSupported"]).filter { $0 != "-1" }
            if !power.isEmpty, !powers.contains(power) { powers.append(power) }
            return WiFiRadioControl(
                id: i, base: b, name: s.string(b + "Name") ?? "Radio \(i)", status: s.string(b + "Status"),
                enabled: s.bool(b + "Enable"),
                band: s.string(b + "OperatingFrequencyBand") ?? s.string(b + "SupportedFrequencyBands"),
                channel: s[b + "Channel"] ?? "", possibleChannels: list(s[b + "PossibleChannels"]).filter { !$0.contains("-") },
                bandwidth: bandwidth, bandwidthOptions: bandwidths, autoChannel: s.bool(b + "AutoChannelEnable"),
                standards: s[b + "OperatingStandards"] ?? "", supportedStandards: list(s[b + "SupportedStandards"]),
                transmitPower: power, transmitPowerOptions: powers,
                writable: Set(leaves.filter { s.isWritable(b + $0) }))
        }
    }

    static func ssids(_ s: WUSPSnapshot) -> [WiFiSSIDControl] {
        // AccessPoint rows by the SSID they serve.
        var apBySSID: [String: Int] = [:]
        for i in s.instances("Device.WiFi.AccessPoint.") {
            if let ref = s.string("Device.WiFi.AccessPoint.\(i).SSIDReference") { apBySSID[ref] = i }
        }
        return s.instances("Device.WiFi.SSID.").map { i in
            let b = "Device.WiFi.SSID.\(i)."
            let ap = apBySSID[b] ?? apBySSID[String(b.dropLast())]
            let ssidEnable = b + "Enable"
            let apEnable = ap.map { "Device.WiFi.AccessPoint.\($0).Enable" } ?? ""
            let enablePath = s.isWritable(ssidEnable) || apEnable.isEmpty ? ssidEnable : apEnable
            let broadcastPath = ap.map { "Device.WiFi.AccessPoint.\($0).SSIDAdvertisementEnabled" } ?? ""
            return WiFiSSIDControl(
                id: i, name: s.string(b + "Name") ?? "SSID \(i)", ssid: s[b + "SSID"] ?? "", status: s.string(b + "Status"),
                enabled: s.bool(ssidEnable) ?? ap.flatMap { s.bool("Device.WiFi.AccessPoint.\($0).Enable") },
                bssid: s.string(b + "BSSID"),
                stations: ap.flatMap { s.int("Device.WiFi.AccessPoint.\($0).AssociatedDeviceNumberOfEntries") },
                enablePath: enablePath, ssidPath: b + "SSID",
                broadcast: broadcastPath.isEmpty ? nil : s.bool(broadcastPath), broadcastPath: broadcastPath,
                enableWritable: s.isWritable(enablePath), ssidWritable: s.isWritable(b + "SSID"),
                broadcastWritable: !broadcastPath.isEmpty && s.isWritable(broadcastPath))
        }
    }

    static func firewallAddress(_ ip: String?, _ mask: String?) -> String {
        guard let ip, !ip.isEmpty else { return "" }
        guard let mask, !mask.isEmpty, !ip.contains("/") else { return ip }
        return ip + "/" + mask
    }

    static func firewall(_ s: WUSPSnapshot) -> [FirewallChainControl] {
        s.instances("Device.Firewall.Chain.").compactMap { c -> FirewallChainControl? in
            let cb = "Device.Firewall.Chain.\(c)."
            guard let name = s[cb + "Name"] else { return nil }
            let rules = s.instances(cb + "Rule.").map { r -> FirewallRuleControl in
                let b = cb + "Rule.\(r)."
                return FirewallRuleControl(chainIndex: c, index: r, base: b, enabled: s.bool(b + "Enable") ?? true,
                                           description: s.string(b + "Description"), target: s[b + "Target"] ?? "",
                                           proto: s[b + "Protocol"] ?? "",
                                           source: firewallAddress(s[b + "SourceIP"], s[b + "SourceMask"]),
                                           destination: firewallAddress(s[b + "DestIP"], s[b + "DestMask"]),
                                           sourcePort: s[b + "SourcePort"] ?? "", destinationPort: s[b + "DestPort"] ?? "")
            }
            return FirewallChainControl(id: c, name: name.isEmpty ? "Chain \(c)" : name, rules: rules)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The web's firewallProtocolLabel.
    public static func protocolLabel(_ value: String) -> String {
        switch value.trimmingCharacters(in: .whitespaces).lowercased() {
        case "6", "tcp": return "TCP"
        case "17", "udp": return "UDP"
        case "1", "icmp": return "ICMP"
        case "58", "icmpv6": return "ICMPv6"
        case "-1", "0", "all", "": return "Any"
        default: return value.uppercased()
        }
    }

    /// The web's firewallPort: "" means any.
    public static func port(_ value: String) -> String {
        let v = value.trimmingCharacters(in: .whitespaces)
        return v == "0" || v == "-1" ? "" : v
    }

    static func cellular(_ s: WUSPSnapshot) -> [CellularControlCard] {
        var indexes = Set(s.instances("Device.Cellular.Interface."))
        indexes.formUnion(s.instances("Device.WUSP_CellularTelemetry.Interface."))
        indexes.formUnion(s.instances("Device.WUSP_CellularControl.Interface."))
        return indexes.sorted().compactMap { i -> CellularControlCard? in
            let base = "Device.Cellular.Interface.\(i)."
            let cb = "Device.WUSP_CellularControl.Interface.\(i)."
            let ops = (s[cb + "SupportedOperations"] ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var apnPrefix = ""
            for a in s.instances("Device.Cellular.AccessPoint.") where s["Device.Cellular.AccessPoint.\(a).Interface"] == base {
                apnPrefix = "Device.Cellular.AccessPoint.\(a)."
                break
            }
            if apnPrefix.isEmpty {
                let direct = "Device.Cellular.AccessPoint.\(i)."
                if s.string(direct + "APN") != nil || s.string(direct + "Enable") != nil { apnPrefix = direct }
            }
            var controlPaths = [base + "Enable"]
            if !apnPrefix.isEmpty { controlPaths += ["Enable", "APN", "Username", "Password", "IPVersion", "Type"].map { apnPrefix + $0 } }
            let controls = controlPaths.filter { s[$0] != nil && s.isWritable($0) }.map { WUSPParam($0, s[$0] ?? "") }
            let card = CellularControlCard(
                id: i, name: s.string(base + "Name") ?? s.string(base + "Alias") ?? "Modem \(i)", controlBase: cb,
                modemPath: s[cb + "ModemPath"] ?? "", functionality: s[cb + "ModemFunctionality"] ?? "",
                simSlot: s[cb + "SIMSlot"] ?? "", imeiOverride: s[cb + "IMEIOverride"] ?? "",
                apnProfile: s[cb + "APNProfileNumber"] ?? "", apnPDPType: s[cb + "APNPDPType"] ?? "", apn: s[cb + "APN"] ?? "",
                operations: ops, lastCommandStatus: s.string(cb + "LastCommandStatus"),
                lastCommandOutput: s.string(cb + "LastCommandOutput"), sms: smsInbox(s[cb + "SMSInboxJSON"]),
                controls: controls)
            // The web's meaningfulCellularCard: skip placeholder data interfaces.
            let path = card.modemPath.trimmingCharacters(in: .whitespaces)
            let placeholder = path.isEmpty || path.range(of: #"^rmnet_data\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil
            let hasConfig = !card.controls.isEmpty || !card.operations.isEmpty || !card.apn.isEmpty
            let hasStats = (s.int64(base + "Stats.BytesReceived") ?? 0) > 0 || (s.int64(base + "Stats.BytesSent") ?? 0) > 0
            let status = (s.string(base + "Status") ?? "").lowercased()
            if !placeholder || hasConfig || hasStats || status == "up" { return card }
            return nil
        }
    }

    /// The web's parseSMSInbox (shared/lib/sms.ts), without the UCS-2 guess.
    public static func smsInbox(_ raw: String?) -> [SMSMessage] {
        guard let raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty,
              var decoded = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]) else { return [] }
        if let inner = decoded as? String,
           let again = try? JSONSerialization.jsonObject(with: Data(inner.utf8)) { decoded = again }
        var rows: [Any] = []
        if let array = decoded as? [Any] {
            rows = array
        } else if let object = decoded as? [String: Any] {
            for key in ["messages", "sms", "items", "data", "results"] {
                if let a = object[key] as? [Any] { rows = a; break }
            }
        }
        func field(_ o: [String: Any], _ names: [String]) -> String {
            for n in names {
                switch o[n] {
                case let v as String: return String(v.filter { !$0.unicodeScalars.contains(where: isUnsafeScalar) }.prefix(2048))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                case let v as NSNumber: return v.stringValue
                default: continue
                }
            }
            return ""
        }
        return rows.prefix(100).enumerated().compactMap { position, row in
            guard let o = row as? [String: Any] else { return nil }
            let index = field(o, ["index", "id", "messageIndex", "slot"])
            let storage = field(o, ["storage", "memory", "store"]).uppercased()
            let sender = field(o, ["number", "phone", "from", "sender", "address"])
            let time = field(o, ["time", "timestamp", "date", "receivedAt"])
            let status = field(o, ["status", "state", "type"])
            let body = field(o, ["body", "message", "text", "content"])
            if index.isEmpty && sender.isEmpty && time.isEmpty && status.isEmpty && body.isEmpty { return nil }
            let st = storage.isEmpty ? "SM" : storage
            return SMSMessage(id: "\(st)-\(index.isEmpty ? "sms" : index)-\(time.isEmpty ? String(position) : time)-\(sender)",
                              storage: st, index: index, sender: sender, timestamp: time, status: status, body: body)
        }
    }

    /// Control and bidi-override characters an SMS must not carry.
    private static func isUnsafeScalar(_ u: Unicode.Scalar) -> Bool {
        let v = u.value
        if v == 0x0A || v == 0x09 { return false }
        return v < 0x20 || (0x7F...0x9F).contains(v) || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
    }

    /// The web's DNS address check (SettingsDns isIP).
    public static func isIPAddress(_ value: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1
    }
}
