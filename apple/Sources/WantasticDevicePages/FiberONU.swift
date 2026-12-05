import Foundation

// A device on the far side of a fibre drop (web: WuspOnuTab.svelte,
// lib/onuFiber.ts, SettingsOnu*.svelte): `Device.WUSP_ONU.`. The ONU's
// identity and optics, its PON counters, and the router behind it
// (`Network.`: ports, WAN, Wi-Fi, routes, firewall, DHCP and DNS).

public struct ONUInterface: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var name: String
    public var mac: String
    public var ipv4: String
    public var up: Bool?
    public var enabled: Bool?
    public var role: String
    public var lanPort: Int?
    public var bridge: String
    public var controllable: Bool?
    public var operState: String
    public var rxBytes: Double?
    public var txBytes: Double?
}

public struct ONURoute: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var iface: String
    public var destination: String
    public var gateway: String
    public var mask: String
    public var metric: Double?
    public var isDefault: Bool { destination == "0.0.0.0" || destination == "default" || destination.hasSuffix("/0") }
}

public struct ONUFirewallRule: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var table: String
    public var chain: String
    public var type: String
    public var policy: String
    public var raw: String
}

public struct ONULease: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var expires: String
    public var mac: String
    public var ip: String
    public var hostname: String
}

public struct ONURadio: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var band: String
    public var enabled: Bool?
    public var up: Bool?
    public var channel: Int?
    public var autoChannel: Bool?
    public var bandwidth: String
    public var mode: String
    public var country: String
    public var writable: [String]
    public var ssidWritable: [String]
    public var channelsAvailable: [Int]
    public var bandwidthsAvailable: [String]
    public var modesAvailable: [String]

    /// The web's `radioCan`: an agent that lists nothing can only switch
    /// the radio (legacy Set); otherwise what it lists.
    public func can(_ leaf: String) -> Bool {
        writable.isEmpty ? (leaf == "Enable" && enabled != nil) : writable.contains(leaf)
    }
    public func ssidCan(_ leaf: String) -> Bool { ssidWritable.contains(leaf) }
    /// Writes go through `WLAN.Apply()`; a legacy agent takes a Set.
    public var legacy: Bool { writable.isEmpty }
}

public struct ONUSSID: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var name: String
    public var radio: Int?
    public var band: String
    public var iface: String
    public var enabled: Bool?
    public var hidden: Bool?
    public var authMode: String
    public var encryption: String
    public var maxStations: Int?
    public var stations: Int?
}

public struct ONUStation: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var iface: String
    public var band: String
    public var mac: String
    public var signal: String
    public var phyMode: String
    public var rxBitrate: String
    public var txBitrate: String
    public var connected: String
}

public struct ONUWAN: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var prefix: String
    public var name: String
    public var active: Bool?
    public var vlanMode: String
    public var vlanID: String
    public var mode: String
    public var services: String
    public var ip: String
    public var status: String
}

public struct ONUOverview: Sendable, Equatable {
    public static let prefix = "Device.WUSP_ONU."
    public static let network = prefix + "Network."

    public var installed = false
    public var enabled = false
    public var status = ""
    public var statusDetail = ""
    public var mode = ""
    public var linkUp: Bool?
    public var activation = ""
    public var rogue = false
    public var oltType = ""
    public var identity: [(String, String)] = []
    public var temperatureC: Double?
    public var voltage: Double?
    public var biasMa: Double?
    public var txDbm: Double?
    public var rxDbm: Double?
    public var los: Bool?
    public var pon: [(String, String)] = []
    public var operations: [String] = []
    public var binaryRestore = false
    public var interfaces: [ONUInterface] = []
    public var routes: [ONURoute] = []
    public var firewall: [ONUFirewallRule] = []
    public var dhcpEnabled: Bool?
    public var leases: [ONULease] = []
    public var dnsServers: [(index: Int, address: String)] = []
    public var searchDomain = ""
    public var radios: [ONURadio] = []
    public var ssids: [ONUSSID] = []
    public var stations: [ONUStation] = []
    public var wan: [ONUWAN] = []
    public var hasNetwork = false
    public var values: [String: String] = [:]

    public static func == (a: ONUOverview, b: ONUOverview) -> Bool { a.values == b.values }

    public var live: Bool { status == "ok" }
    public var isPresent: Bool { installed }

    /// Listed in SupportedOperations, or any command on an agent that
    /// lists none (an older one).
    public func offers(_ op: String) -> Bool { operations.isEmpty || operations.contains(op) }

    public static func from(_ s: WUSPSnapshot) -> ONUOverview? {
        var values: [String: String] = [:]
        for (k, v) in s.values where k.hasPrefix(prefix) { values[k] = v }
        guard !values.isEmpty else { return nil }
        let v = { (leaf: String) in values[prefix + leaf] }
        let n = { (leaf: String) in WUSPTable.number(v(leaf)) }
        let flag = { (x: String?) -> Bool? in x == nil || x == "" ? nil : WUSPTable.flag(x) }
        var o = ONUOverview()
        o.values = values
        o.status = v("Status") ?? ""
        o.installed = v("Installed") == nil ? o.status != "not_installed" : WUSPTable.flag(v("Installed"))
        o.enabled = v("Enable") == nil ? o.installed : WUSPTable.flag(v("Enable"))
        o.statusDetail = v("StatusDetail") ?? ""
        o.mode = v("Mode") ?? ""
        let link = v("LinkStatus") ?? ""
        o.linkUp = link.isEmpty ? nil : link == "up"
        o.activation = v("ActivationState") ?? ""
        o.rogue = WUSPTable.flag(v("RogueState"))
        o.oltType = v("OltType") ?? ""
        o.identity = [("SerialNumber", v("SerialNumber")), ("MacAddress", v("MacAddress")), ("Manufacturer", v("Manufacturer")),
                      ("ModelName", v("ModelName")), ("FirmwareVersion", v("FirmwareVersion")), ("HardwareVersion", v("HardwareVersion")),
                      ("OUI", v("OUI"))]
            .compactMap { k, x in x.flatMap { $0.isEmpty ? nil : (k, $0) } }
        o.temperatureC = n("Temperature")
        o.voltage = n("Voltage")
        o.biasMa = n("BiasCurrent")
        o.txDbm = n("TxPower")
        o.rxDbm = n("RxPower")
        o.los = flag(v("Los"))
        o.pon = [("EqualizationDelay", v("EqualizationDelay")), ("GemRxCount", v("GemRxCount")), ("GemTxCount", v("GemTxCount")),
                 ("RxCrcErrorCount", v("RxCrcErrorCount")), ("GemHecErrorCount", v("GemHecErrorCount"))]
            .compactMap { k, x in x.flatMap { $0.isEmpty ? nil : (k, $0) } }
        o.operations = WUSPTable.list(v("SupportedOperations"))
        o.binaryRestore = WUSPTable.flag(v("BinaryRestoreConfigSupported"))
        let net = network
        o.hasNetwork = values.keys.contains { $0.hasPrefix(net) }
        o.interfaces = WUSPTable.rows(values, net + "Interface.").map { r in
            ONUInterface(index: r.instance, name: r["Name"] ?? "", mac: r["MACAddress"] ?? "", ipv4: r["IPv4Address"] ?? "",
                         up: flag(r["Up"]), enabled: flag(r["Enable"]), role: r["Role"] ?? "",
                         lanPort: WUSPTable.number(r["LANPort"]).map(Int.init), bridge: r["Bridge"] ?? "",
                         controllable: flag(r["Controllable"]), operState: r["OperState"] ?? "",
                         rxBytes: WUSPTable.number(r["RxBytes"]), txBytes: WUSPTable.number(r["TxBytes"]))
        }
        o.routes = WUSPTable.rows(values, net + "Route.").map { r in
            ONURoute(index: r.instance, iface: r["Interface"] ?? "", destination: r["Destination"] ?? "", gateway: r["Gateway"] ?? "",
                     mask: r["Mask"] ?? "", metric: WUSPTable.number(r["Metric"]))
        }
        o.firewall = WUSPTable.rows(values, net + "Firewall.Rule.").map { r in
            ONUFirewallRule(index: r.instance, table: r["Table"] ?? "", chain: r["Chain"] ?? "", type: r["Type"] ?? "",
                            policy: r["Policy"] ?? "", raw: r["Raw"] ?? "")
        }
        o.dhcpEnabled = flag(values[net + "DHCP.Enable"])
        o.leases = WUSPTable.rows(values, net + "DHCP.Lease.").map { r in
            ONULease(index: r.instance, expires: r["Expires"] ?? "", mac: r["MACAddress"] ?? "", ip: r["IPAddress"] ?? "", hostname: r["Hostname"] ?? "")
        }
        o.searchDomain = values[net + "DNS.SearchDomain"] ?? ""
        o.dnsServers = WUSPTable.rows(values, net + "DNS.Server.").map { ($0.instance, $0["Address"] ?? "") }
        o.radios = WUSPTable.rows(values, net + "Radio.").map { r in
            ONURadio(index: r.instance, band: r["Band"] ?? "", enabled: flag(r["Enable"]), up: flag(r["Up"]),
                     channel: WUSPTable.number(r["Channel"]).map(Int.init), autoChannel: flag(r["AutoChannel"]),
                     bandwidth: r["Bandwidth"] ?? "", mode: r["Mode"] ?? "", country: r["Country"] ?? "",
                     writable: WUSPTable.list(r["Writable"]), ssidWritable: WUSPTable.list(r["SSIDWritable"]),
                     channelsAvailable: WUSPTable.list(r["ChannelsAvailable"]).compactMap { Int($0) }.filter { $0 > 0 },
                     bandwidthsAvailable: WUSPTable.list(r["BandwidthsAvailable"]), modesAvailable: WUSPTable.list(r["ModesAvailable"]))
        }
        o.ssids = WUSPTable.rows(values, net + "SSID.").map { r in
            ONUSSID(index: r.instance, name: r["Name"] ?? "", radio: WUSPTable.number(r["Radio"]).map(Int.init), band: r["Band"] ?? "",
                    iface: r["Interface"] ?? "", enabled: flag(r["Enable"]), hidden: flag(r["Hidden"]), authMode: r["AuthMode"] ?? "",
                    encryption: r["Encryption"] ?? "", maxStations: WUSPTable.number(r["MaxStations"]).map(Int.init),
                    stations: WUSPTable.number(r["StationCount"]).map(Int.init))
        }
        o.stations = WUSPTable.rows(values, net + "Station.").map { r in
            ONUStation(index: r.instance, iface: r["Interface"] ?? "", band: r["Band"] ?? "", mac: r["MACAddress"] ?? "",
                       signal: r["Signal"] ?? "", phyMode: r["PhyMode"] ?? "", rxBitrate: r["RxBitrate"] ?? "",
                       txBitrate: r["TxBitrate"] ?? "", connected: r["ConnectedTime"] ?? "")
        }
        o.wan = WUSPTable.rows(values, net + "WAN.").map { r in
            ONUWAN(index: r.instance, prefix: r.prefix, name: r["Name"] ?? "", active: flag(r["Active"]), vlanMode: r["VLANMode"] ?? "",
                   vlanID: r["VLANID"] ?? "", mode: r["Mode"] ?? "", services: r["ServiceList"] ?? "", ip: r["IPAddress"] ?? "",
                   status: r["Status"] ?? "")
        }
        return o
    }

    /// The SSIDs of a radio.
    public func ssids(of radio: ONURadio) -> [ONUSSID] { ssids.filter { $0.radio == radio.index } }
}

/// The ONU writes, as the web sends them.
public enum ONUWrites {
    static let n = ONUOverview.network

    /// A change to one radio and its SSIDs (`buildWifiChangeSet`).
    public struct RadioDraft: Sendable, Equatable {
        public var enabled: Bool?
        public var channel: String?
        public var bandwidth: String?
        public var mode: String?
        public var ssids: [Int: SSIDDraft] = [:]
        public init() {}
    }

    public struct SSIDDraft: Sendable, Equatable {
        public var name: String?
        public var enabled: Bool?
        public var hidden: Bool?
        public var passphrase: String?
        public var maxStations: String?
        public init() {}
    }

    /// The inputs of one Wi-Fi apply, only what changed and only what the
    /// agent says it writes; a problem stops the apply.
    public static func wifi(_ radio: ONURadio, _ ssids: [ONUSSID], _ d: RadioDraft) -> (inputs: [WUSPParam], problem: String?) {
        var out: [WUSPParam] = []
        var problem: String?
        let r = n + "Radio.\(radio.index)."
        if let e = d.enabled, e != radio.enabled, radio.can("Enable") { out.append(WUSPParam(r + "Enable", e ? "true" : "false")) }
        if let c = d.channel, c != radio.channel.map(String.init) ?? "", radio.can("Channel") { out.append(WUSPParam(r + "Channel", c)) }
        if let b = d.bandwidth, b != radio.bandwidth, radio.can("Bandwidth") { out.append(WUSPParam(r + "Bandwidth", b)) }
        if let m = d.mode, m != radio.mode, radio.can("Mode") { out.append(WUSPParam(r + "Mode", m)) }
        for ssid in ssids {
            guard let s = d.ssids[ssid.index] else { continue }
            let p = n + "SSID.\(ssid.index)."
            let before = out.count
            if let name = s.name, name != ssid.name, radio.ssidCan("Name") {
                let t = name.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.utf8.count > 32 { problem = "ssidName" }
                out.append(WUSPParam(p + "Name", name))
            }
            if let e = s.enabled, e != ssid.enabled, radio.ssidCan("Enable") { out.append(WUSPParam(p + "Enable", e ? "true" : "false")) }
            if let h = s.hidden, h != (ssid.hidden ?? false), radio.ssidCan("Hidden") { out.append(WUSPParam(p + "Hidden", h ? "true" : "false")) }
            if let pass = s.passphrase, !pass.isEmpty, ssid.authMode.uppercased() != "OPEN", radio.ssidCan("Passphrase") {
                if pass.count < 8 || pass.count > 63 { problem = "passphrase" }
                out.append(WUSPParam(p + "Passphrase", pass))
            }
            if let m = s.maxStations?.trimmingCharacters(in: .whitespaces), m != (ssid.maxStations.map(String.init) ?? ""),
               radio.ssidCan("MaxStations") {
                if Int(m).map({ $0 < 1 || $0 > 128 }) ?? true { problem = "maxStations" }
                out.append(WUSPParam(p + "MaxStations", m))
            }
            if out.count > before, !ssid.iface.isEmpty { out.insert(WUSPParam(p + "Interface", ssid.iface), at: before) }
        }
        return (out, problem)
    }

    public static let wifiApply = n + "WLAN.Apply()"
    public static let wifiRestart = n + "WLAN.Restart()"
    public static let kickStation = n + "WLAN.KickStation()"

    public static func kick(_ s: ONUStation) -> [WUSPParam] {
        [WUSPParam(n + "WLAN.MACAddress", s.mac)] + (s.iface.isEmpty ? [] : [WUSPParam(n + "WLAN.Interface", s.iface)])
    }

    public static let routeAdd = n + "Route.Add()"
    public static let routeDelete = n + "Route.Delete()"

    /// `Route.Add()`: Destination (CIDR or address), Gateway and Interface
    /// when given.
    public static func routeAddInputs(destination: String, gateway: String, iface: String) -> [WUSPParam] {
        [("Destination", destination), ("Gateway", gateway), ("Interface", iface)]
            .map { ($0, $1.trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.1.isEmpty }
            .map { WUSPParam(n + "Route." + $0.0, $0.1) }
    }

    public static func routeDeleteInputs(_ r: ONURoute) -> [WUSPParam] {
        [WUSPParam(n + "Route.Destination", r.destination)] + (r.gateway.isEmpty ? [] : [WUSPParam(n + "Route.Gateway", r.gateway)])
    }

    public static let firewallDelete = n + "Firewall.DeleteRule()"
    public static let firewallFlush = n + "Firewall.FlushChain()"

    /// `Firewall.DeleteRule()` takes the rule as iptables delete
    /// arguments (`-t filter -D INPUT …` from `-A INPUT …`); nil for a
    /// policy line or a rule that isn't an append.
    public static func firewallDeleteArgs(_ r: ONUFirewallRule) -> String? {
        guard r.type == "rule", r.raw.range(of: #"^-A\s+\S"#, options: .regularExpression) != nil else { return nil }
        let rest = r.raw.replacingOccurrences(of: #"^-A\s+"#, with: "", options: .regularExpression)
        return "-t \(r.table.isEmpty ? "filter" : r.table) -D \(rest)"
    }

    public static func firewallDeleteInputs(_ r: ONUFirewallRule) -> [WUSPParam]? {
        firewallDeleteArgs(r).map { [WUSPParam(n + "Firewall.Rule", $0)] }
    }

    public static func flushInputs(table: String, chain: String) -> [WUSPParam] {
        [WUSPParam(n + "Firewall.Table", table), WUSPParam(n + "Firewall.Chain", chain)]
    }

    public static let dhcpRestart = n + "DHCP.Restart()"
    public static let dnsRestart = n + "DNS.Restart()"

    public static func dhcp(_ on: Bool) -> [WUSPParam] { [WUSPParam(n + "DHCP.Enable", on ? "true" : "false")] }

    public static func dnsServer(_ index: Int, _ address: String) -> WUSPParam {
        WUSPParam(n + "DNS.Server.\(index).Address", address.trimmingCharacters(in: .whitespaces))
    }

    public static func interfaceEnable(_ i: ONUInterface, _ on: Bool) -> [WUSPParam] {
        [WUSPParam(n + "Interface.\(i.index).Enable", on ? "true" : "false")]
    }

    /// WAN edits (VLAN mode, VLAN id, connection mode), changed leaves only.
    public static func wan(_ w: ONUWAN, vlanMode: String?, vlanID: String?, mode: String?) -> [WUSPParam] {
        var out: [WUSPParam] = []
        if let vlanMode, vlanMode != w.vlanMode { out.append(WUSPParam(w.prefix + "VLANMode", vlanMode)) }
        if let vlanID = vlanID?.trimmingCharacters(in: .whitespaces), vlanID != w.vlanID { out.append(WUSPParam(w.prefix + "VLANID", vlanID)) }
        if let mode, mode != w.mode { out.append(WUSPParam(w.prefix + "Mode", mode)) }
        return out
    }

    /// SettingsOnu.svelte's commands.
    public static let reboot = ONUOverview.prefix + "Reboot()"
    public static let factoryRestore = ONUOverview.prefix + "FactoryRestore()"
    public static let backupConfig = ONUOverview.prefix + "BackupConfig()"
    public static let restoreConfig = ONUOverview.prefix + "RestoreConfig()"
    public static let backupNetworkConfig = n + "BackupNetworkConfig()"
    public static let configPath = ONUOverview.prefix + "Config"
    public static let networkConfigPath = n + "Config"
    public static let typedWord = "RESTORE"
}
