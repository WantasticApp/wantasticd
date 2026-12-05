import Foundation

// The Fiber tab of a GPON OLT (web: WuspFiberTab.svelte, lib/oltFiber.ts,
// lib/oltControls.ts). Everything is read from the stored snapshot under
// `Device.WUSP_OLT.`; writes go through the page's SendSet / SendOperate.
// Rows are keyed by their instance number, never by a reported serial or
// name (two ONUs can report the same serial).

/// One table row: its instance number and its leaves (`Name`, `Status`, …).
public struct WUSPTableRow: Sendable, Equatable, Identifiable {
    public var id: Int { instance }
    public var instance: Int
    /// `Device.WUSP_OLT.ONU.3.`
    public var prefix: String
    public var cells: [String: String]

    public subscript(_ leaf: String) -> String? { cells[leaf] }
}

public enum WUSPTable {
    /// The rows of `prefix` + `{i}.Leaf`, sorted by instance. Paths with a
    /// deeper leaf (`ONU.3.Port.1.Name`) and command inputs (`ONU.Index`)
    /// are not rows.
    public static func rows(_ values: [String: String], _ prefix: String) -> [WUSPTableRow] {
        var out: [Int: [String: String]] = [:]
        for (path, value) in values where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            guard let dot = rest.firstIndex(of: "."), let n = Int(rest[rest.startIndex..<dot]), n > 0 else { continue }
            let leaf = rest[rest.index(after: dot)...]
            guard !leaf.isEmpty, !leaf.contains(".") else { continue }
            out[n, default: [:]][String(leaf)] = value
        }
        return out.keys.sorted().map { WUSPTableRow(instance: $0, prefix: prefix + "\($0).", cells: out[$0] ?? [:]) }
    }

    static func number(_ v: String?) -> Double? {
        guard let t = v?.trimmingCharacters(in: .whitespaces), !t.isEmpty, let n = Double(t), n.isFinite else { return nil }
        return n
    }

    static func flag(_ v: String?) -> Bool { v == "true" || v == "1" }

    static func list(_ v: String?) -> [String] {
        (v ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

public enum Tone: String, Sendable { case good, warn, bad, info, muted }

public struct OLTPort: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var name: String
    /// "pon", "ge", "xge" or "other".
    public var type: String
    public var enabled: Bool
    public var up: Bool
    public var speedMbps: Double
    public var onlineONUs: Int
    public var totalONUs: Int
}

public struct OLTONU: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    /// The table instance (`ONU.{index}.`): the row identity.
    public var index: Int
    /// The OLT's own ONU id ("0/1/3"), the command input.
    public var onuID: String
    public var port: String
    public var serial: String
    public var model: String
    public var status: String
    public var runState: String
    public var enabled: Bool
    public var rxDbm: Double?
    public var txDbm: Double?
    public var distanceM: Double?
    public var uptimeS: Double?
    public var voltage: Double?
    public var biasMa: Double?
    public var temperatureC: Double?
    public var configState: String
    public var ethUp: Bool?
    public var lastDownCause: String
}

public struct OLTAlarm: Sendable, Equatable, Identifiable {
    public var id: Int
    public var time: Date?
    public var severity: String
    public var message: String
}

public struct OLTLogEntry: Sendable, Equatable, Identifiable {
    public var id: Int
    public var time: String
    public var type: String
    public var message: String
}

public struct OLTLineProfile: Sendable, Equatable, Identifiable {
    public var id: Int
    public var profileID: String
    public var name: String
    public var ontType: String
    public var mappingMode: String
    public var trafficMode: String
}

public struct OLTProvisioned: Sendable, Equatable, Identifiable {
    public var id: Int
    public var prefix: String
    public var onuID: String
    public var mode: String
    public var info: String
    public var lineID: String
    public var desc: String
}

public struct OLTOverview: Sendable, Equatable {
    public static let prefix = "Device.WUSP_OLT."

    public var installed = false
    public var enabled = false
    /// "ok", "disabled", "not_installed", "api_error", "login_error", "".
    public var status = ""
    public var statusDetail = ""
    public var lastCollect: Date?
    public var totalONUs = 0
    public var onlineONUs = 0
    public var temperatureC: Double?
    public var ponTemperatureC: Double?
    public var alarmHighC: Double?
    public var fanRpm: Double?
    public var cpuPercent: Double?
    public var memoryPercent: Double?
    public var uptimeS: Double?
    public var operations: [String] = []
    public var lastOperation = (status: "", code: "", message: "")
    public var controlSchemaVersion = ""
    public var autoSave: Bool?
    public var ports: [OLTPort] = []
    public var onus: [OLTONU] = []
    public var alarms: [OLTAlarm] = []
    public var syslog: [OLTLogEntry] = []
    public var lineProfiles: [OLTLineProfile] = []
    public var provisioned: [OLTProvisioned] = []
    /// Every `Device.WUSP_OLT.` value (the controls panel reads them).
    public var values: [String: String] = [:]
    /// The control schema stored with the snapshot, parsed once.
    public var schema: OLTControlSchema?

    public static func == (a: OLTOverview, b: OLTOverview) -> Bool { a.values == b.values }

    public var live: Bool { status == "ok" }
    public var ponPorts: [OLTPort] { ports.filter { $0.type == "pon" } }
    public var uplinks: [OLTPort] { ports.filter { $0.type != "pon" } }

    public func value(_ leaf: String) -> String? { values[Self.prefix + leaf] }

    /// The web's `parseOlt`; nil when the snapshot has no OLT values.
    public static func from(_ s: WUSPSnapshot) -> OLTOverview? {
        var values: [String: String] = [:]
        for (k, v) in s.values where k.hasPrefix(prefix) { values[k] = v }
        guard !values.isEmpty else { return nil }
        var o = OLTOverview()
        o.values = values
        let v = { (leaf: String) in values[prefix + leaf] }
        let n = { (leaf: String) in WUSPTable.number(v(leaf)) }
        o.ports = WUSPTable.rows(values, prefix + "PONPort.").map { r in
            let t = r["Type"] ?? ""
            return OLTPort(index: r.instance, name: (r["Name"]).flatMap { $0.isEmpty ? nil : $0 } ?? "port\(r.instance)",
                           type: ["pon", "ge", "xge"].contains(t) ? t : "other",
                           enabled: r["Enable"] == nil ? true : WUSPTable.flag(r["Enable"]), up: r["Status"] == "up",
                           speedMbps: WUSPTable.number(r["Speed"]) ?? 0,
                           onlineONUs: Int(WUSPTable.number(r["OnlineONUs"]) ?? 0), totalONUs: Int(WUSPTable.number(r["TotalONUs"]) ?? 0))
        }
        o.onus = WUSPTable.rows(values, prefix + "ONU.").map { r in
            let cause = (r["LastDownCause"] ?? "").trimmingCharacters(in: .whitespaces)
            return OLTONU(index: r.instance, onuID: r["Index"] ?? "", port: r["PONPort"] ?? "", serial: r["SerialNumber"] ?? "",
                          model: r["Model"] ?? "", status: r["Status"] ?? "", runState: r["RunState"] ?? "",
                          enabled: r["Enable"] == nil ? true : WUSPTable.flag(r["Enable"]),
                          rxDbm: WUSPTable.number(r["RxPower"]), txDbm: WUSPTable.number(r["TxPower"]),
                          distanceM: WUSPTable.number(r["Distance"]), uptimeS: WUSPTable.number(r["UpTime"]),
                          voltage: WUSPTable.number(r["Voltage"]), biasMa: WUSPTable.number(r["BiasCurrent"]),
                          temperatureC: WUSPTable.number(r["Temperature"]), configState: r["ConfigState"] ?? "",
                          ethUp: r["EthPortUp"] == nil ? nil : WUSPTable.flag(r["EthPortUp"]),
                          lastDownCause: cause == "-" || cause == "--" ? "" : cause)
        }
        o.status = v("Status") ?? ""
        o.installed = v("Installed") == nil ? o.status != "not_installed" : WUSPTable.flag(v("Installed"))
        o.enabled = v("Enable") == nil ? o.installed : WUSPTable.flag(v("Enable"))
        o.statusDetail = v("StatusDetail") ?? ""
        o.lastCollect = n("LastCollectTime").flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        o.totalONUs = Int(n("TotalONUs") ?? Double(o.onus.count))
        o.onlineONUs = Int(n("OnlineONUs") ?? Double(o.onus.filter { $0.status == "online" }.count))
        o.temperatureC = n("Temperature")
        o.ponTemperatureC = n("PonTemperature")
        o.alarmHighC = n("TemperatureAlarmHigh")
        o.fanRpm = n("FanSpeed")
        o.cpuPercent = n("CpuPercent")
        o.memoryPercent = n("MemoryPercent")
        o.uptimeS = n("Uptime")
        o.operations = WUSPTable.list(v("SupportedOperations"))
        o.lastOperation = (v("LastOperationStatus") ?? "", v("LastOperationCode") ?? "", v("LastOperationMessage") ?? "")
        o.controlSchemaVersion = v("ControlSchemaVersion") ?? ""
        let auto = v("AutoSave") ?? ""
        o.autoSave = auto.isEmpty ? nil : WUSPTable.flag(auto)
        o.schema = OLTControlSchema.inline(values: values, version: o.controlSchemaVersion)
        o.alarms = WUSPTable.rows(values, prefix + "Alarms.").map { r in
            OLTAlarm(id: r.instance, time: WUSPTable.number(r["Time"]).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil },
                     severity: r["Severity"] ?? "", message: r["Message"] ?? "")
        }
        o.syslog = WUSPTable.rows(values, prefix + "Syslog.").map {
            OLTLogEntry(id: $0.instance, time: $0["Time"] ?? "", type: $0["Type"] ?? "", message: $0["Message"] ?? "")
        }
        o.lineProfiles = WUSPTable.rows(values, prefix + "LineProfile.").map {
            OLTLineProfile(id: $0.instance, profileID: $0["ID"] ?? "", name: $0["Name"] ?? "", ontType: $0["ONTType"] ?? "",
                           mappingMode: $0["MappingMode"] ?? "", trafficMode: $0["TrafficMode"] ?? "")
        }
        o.provisioned = WUSPTable.rows(values, prefix + "ProvisionedONU.").map {
            OLTProvisioned(id: $0.instance, prefix: $0.prefix, onuID: $0["OnuID"] ?? "", mode: $0["Mode"] ?? "", info: $0["Info"] ?? "",
                           lineID: $0["LineID"] ?? "", desc: $0["Desc"] ?? "")
        }
        return o
    }

    /// The web's `oltPresent`.
    public var isPresent: Bool { installed }

    /// The web's `oltOffers`: listed, or allowed by the schema, or (a
    /// schema-driven agent / an older agent that lists nothing) assumed.
    public func offers(_ op: String, schema: OLTControlSchema? = nil) -> Bool {
        if operations.contains(op) { return true }
        if let verdict = schema?.commandSupported(Self.prefix + op + "()") { return verdict }
        if !controlSchemaVersion.isEmpty { return true }
        return operations.isEmpty
    }

    /// The Fiber tab's ONU actions: listed, or every one on an agent that
    /// lists nothing (`can` in WuspFiberTab).
    public func canRun(_ op: String) -> Bool { live && (operations.isEmpty || operations.contains(op)) }

    /// Offline, weak and critical ONUs (enabled ones only).
    public var attention: (offline: Int, weak: Int, critical: Int) {
        var r = (offline: 0, weak: 0, critical: 0)
        for onu in onus where onu.enabled {
            if onu.status != "online" {
                if onu.status == "offline" { r.offline += 1 }
                continue
            }
            switch OLTOptics.grade(onu.rxDbm) {
            case .critical: r.critical += 1
            case .low, .overload: r.weak += 1
            default: break
            }
        }
        return r
    }

    /// The provisioning row of an ONU (same OLT ONU id).
    public func provisioning(_ onu: OLTONU) -> OLTProvisioned? {
        onu.onuID.isEmpty ? nil : provisioned.first { $0.onuID == onu.onuID }
    }

    /// The ONUs on `port` (all when empty), filtered by a search over id,
    /// serial, model and description, in port then id order.
    public func onus(port: String = "", search: String = "") -> [OLTONU] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return onus.filter { o in
            (port.isEmpty || o.port == port)
                && (q.isEmpty || [o.onuID, o.serial, o.model, o.port, provisioning(o)?.desc ?? ""].contains { $0.lowercased().contains(q) })
        }.sorted { a, b in
            if a.port != b.port { return a.port.localizedStandardCompare(b.port) == .orderedAscending }
            let c = a.onuID.localizedStandardCompare(b.onuID)
            return c == .orderedSame ? a.index < b.index : c == .orderedAscending
        }
    }
}

public enum OpticalGrade: String, Sendable { case good, low, critical, overload, unknown }

public enum OLTOptics {
    /// GPON class B+ receive thresholds (the web's `rxGrade`).
    public static func grade(_ dbm: Double?) -> OpticalGrade {
        guard let dbm else { return .unknown }
        if dbm > -8 { return .overload }
        if dbm >= -24 { return .good }
        if dbm >= -27 { return .low }
        return .critical
    }

    public static func tone(_ g: OpticalGrade) -> Tone {
        switch g {
        case .good: return .good
        case .low, .overload: return .warn
        case .critical: return .bad
        case .unknown: return .muted
        }
    }

    /// 0…1 across −30…−5 dBm, for the receive bars.
    public static func scale(_ dbm: Double?) -> Double {
        guard let dbm else { return 0 }
        return min(1, max(0, (dbm + 30) / 25))
    }

    public static func onuTone(_ o: OLTONU) -> Tone {
        if !o.enabled { return .muted }
        if o.status == "online" {
            switch grade(o.rxDbm) {
            case .critical: return .bad
            case .good, .unknown: return .good
            default: return .warn
            }
        }
        return o.status == "offline" ? .bad : .muted
    }

    public static func temperatureTone(_ c: Double?, high: Double?) -> Tone {
        guard let c else { return .muted }
        let limit = (high ?? 0) > 0 ? high! : 70
        if c >= limit { return .bad }
        return c >= limit - 10 ? .warn : .good
    }

    public static func loadTone(_ p: Double?) -> Tone {
        guard let p else { return .muted }
        return p >= 90 ? .bad : (p >= 75 ? .warn : .good)
    }

    public static func severityTone(_ s: String) -> Tone {
        let l = s.lowercased()
        if ["crit", "emerg", "alert", "major", "error", "err"].contains(where: l.contains) { return .bad }
        if l.contains("warn") || l.contains("minor") { return .warn }
        return .info
    }

    public static func dbm(_ v: Double?) -> String { v.map { String(format: "%.2f dBm", $0) } ?? "—" }

    public static func distance(_ m: Double?) -> String {
        guard let m else { return "—" }
        return m >= 1000 ? String(format: "%.2f km", m / 1000) : "\(Int(m.rounded())) m"
    }

    public static func speed(_ mbps: Double) -> String {
        guard mbps > 0 else { return "—" }
        return mbps >= 1000 ? "\(mbps / 1000 == (mbps / 1000).rounded() ? String(Int(mbps / 1000)) : String(mbps / 1000)) Gbps" : "\(Int(mbps)) Mbps"
    }

    public static func uptime(_ s: Double?) -> String {
        guard let s, s >= 0 else { return "—" }
        let d = Int(s) / 86_400, h = (Int(s) % 86_400) / 3600, m = (Int(s) % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }
}

/// The ONU commands of the Fiber tab: `Device.WUSP_OLT.ONU.<Op>()` with
/// `ONU.Index`.
public enum OLTONUAction: String, Sendable, CaseIterable, Identifiable {
    case reboot, reset, enable, disable
    public var id: String { rawValue }
    public var op: String {
        switch self {
        case .reboot: return "ONU.Reboot"
        case .reset: return "ONU.Reset"
        case .enable: return "ONU.Enable"
        case .disable: return "ONU.Disable"
        }
    }
    public var command: String { OLTOverview.prefix + op + "()" }
    public func inputs(_ onu: OLTONU) -> [WUSPParam] { [WUSPParam(OLTOverview.prefix + "ONU.Index", onu.onuID)] }
    public var destructive: Bool { self != .enable }
}

// MARK: - The control schema (lib/oltControls.ts)

/// `Device.WUSP_OLT.ControlSchema` (`wusp-olt-controls/1`): every value,
/// table and command the agent can drive, with its limits and effect.
/// Parsed leniently, as the web's `parseOltSchema`: an element needs only
/// its `path`; a field of an unexpected type is ignored, never the element.
public struct OLTControlSchema: Sendable, Equatable {
    public static let format = "wusp-olt-controls/1"

    static func str(_ v: Any?) -> String? {
        switch v {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }
    static func num(_ v: Any?) -> Double? {
        switch v {
        case let n as NSNumber: return n.doubleValue.isFinite ? n.doubleValue : nil
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }
    static func int(_ v: Any?) -> Int? { num(v).map { Int($0) } }
    static func bool(_ v: Any?) -> Bool? {
        switch v {
        case let b as Bool: return b
        case let s as String: return s == "true" || s == "1"
        default: return nil
        }
    }
    static func strs(_ v: Any?) -> [String]? { (v as? [Any]).map { $0.compactMap(str) } }

    public struct Param: Sendable, Equatable, Identifiable {
        public var id: String { path }
        public var path: String
        public var table: String?
        public var name: String
        public var label: String?
        public var type: String?
        public var access: String?
        public var settable: Bool?
        public var effect: String?
        public var group: String?
        public var section: String?
        public var page: String?
        public var units: String?
        public var help: String?
        public var `enum`: [String]?
        public var enumLabels: [String]?
        public var min: Double?
        public var max: Double?
        public var minLength: Int?
        public var maxLength: Int?
        public var pattern: String?

        init?(_ o: [String: Any]) {
            guard let path = str(o["path"]), !path.isEmpty else { return nil }
            self.path = path
            table = str(o["table"])
            let last = path.split(separator: ".").last.map(String.init) ?? path
            name = str(o["name"]) ?? last
            label = str(o["label"]); type = str(o["type"]); access = str(o["access"]); settable = bool(o["settable"])
            effect = str(o["effect"]); group = str(o["group"]); section = str(o["section"]); page = str(o["page"])
            units = str(o["units"]); help = str(o["help"]); `enum` = strs(o["enum"]); enumLabels = strs(o["enumLabels"])
            min = num(o["min"]) ?? num(o["minF"]); max = num(o["max"]) ?? num(o["maxF"])
            minLength = int(o["minLength"]); maxLength = int(o["maxLength"]); pattern = str(o["pattern"])
        }

        public var writable: Bool { settable == true || access == "readWrite" || access == "writeOnly" }
        public var title: String { (label?.isEmpty == false ? label : nil) ?? name }
        public var risky: Bool { effect == "disruptive" || effect == "destructive" }
    }

    public struct Arg: Sendable, Equatable, Identifiable {
        public var id: String { name }
        public var name: String
        public var path: String?
        public var type: String?
        public var required: Bool?
        public var help: String?
        public var `enum`: [String]?
        public var enumLabels: [String]?
        public var min: Double?
        public var max: Double?
        public var minLength: Int?
        public var maxLength: Int?
        public var pattern: String?

        init?(_ o: [String: Any]) {
            guard let name = str(o["name"]), !name.isEmpty else { return nil }
            self.name = name
            path = str(o["path"]); type = str(o["type"]); required = bool(o["required"]); help = str(o["help"])
            `enum` = strs(o["enum"]); enumLabels = strs(o["enumLabels"])
            min = num(o["min"]) ?? num(o["minF"]); max = num(o["max"]) ?? num(o["maxF"])
            minLength = int(o["minLength"]); maxLength = int(o["maxLength"]); pattern = str(o["pattern"])
        }

        static func list(_ v: Any?) -> [Arg]? { (v as? [Any]).map { $0.compactMap { ($0 as? [String: Any]).flatMap(Arg.init) } } }
    }

    public struct Table: Sendable, Equatable, Identifiable {
        public var id: String { path }
        public var path: String
        public var label: String?
        public var group: String?
        public var section: String?
        public var page: String?
        public var help: String?
        public var key: String?
        public var countParam: String?
        public var addable: Bool?
        public var deletable: Bool?

        init?(_ o: [String: Any]) {
            guard let path = str(o["path"]), !path.isEmpty else { return nil }
            self.path = path
            label = str(o["label"]); group = str(o["group"]); section = str(o["section"]); page = str(o["page"])
            help = str(o["help"]); key = str(o["key"]); countParam = str(o["countParam"])
            addable = bool(o["addable"]); deletable = bool(o["deletable"])
        }
    }

    public struct Command: Sendable, Equatable, Identifiable {
        public var id: String { path }
        public var path: String
        public var label: String?
        public var effect: String?
        public var confirm: Bool?
        public var group: String?
        public var section: String?
        public var page: String?
        public var help: String?
        public var supported: Bool?
        public var inputs: [Arg]?
        public var outputs: [Arg]?

        init(path: String, label: String? = nil, effect: String? = nil, confirm: Bool? = nil, supported: Bool? = true,
             inputs: [Arg]? = nil) {
            self.path = path
            self.label = label
            self.effect = effect
            self.confirm = confirm
            self.supported = supported
            self.inputs = inputs
        }

        init?(_ o: [String: Any]) {
            guard let path = str(o["path"]), !path.isEmpty else { return nil }
            self.path = path
            label = str(o["label"]); effect = str(o["effect"]); confirm = bool(o["confirm"]); group = str(o["group"])
            section = str(o["section"]); page = str(o["page"]); help = str(o["help"]); supported = bool(o["supported"])
            inputs = Arg.list(o["inputs"]); outputs = Arg.list(o["outputs"])
        }

        public var title: String {
            if let label, !label.isEmpty { return label }
            return path.replacingOccurrences(of: OLTOverview.prefix, with: "").replacingOccurrences(of: "()", with: "")
        }

        /// The same command with these inputs.
        public func with(inputs: [Arg]?) -> Command {
            var c = self
            c.inputs = inputs
            return c
        }

        /// A command the schema doesn't list.
        public static func bare(_ path: String, inputs: [Arg]?) -> Command {
            Command(path: path, effect: "config", confirm: true, inputs: inputs)
        }

        /// Destructive commands need the typed word; disruptive ones ask.
        public var destructive: Bool { effect == "destructive" }
        public var disruptive: Bool { effect == "disruptive" || effect == "destructive" || confirm == true }
    }

    public var format: String
    public var version: String?
    public var root: String?
    public var params: [Param]
    public var tables: [Table]
    public var operations: [Command]

    public init(format: String = Self.format, version: String? = nil, root: String? = nil, params: [Param] = [],
                tables: [Table] = [], operations: [Command] = []) {
        self.format = format
        self.version = version
        self.root = root
        self.params = params
        self.tables = tables
        self.operations = operations
    }

    /// The web's `parseOltSchema`: nil unless it is this format.
    public static func parse(_ raw: String?) -> OLTControlSchema? {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              str(o["format"]) == format else { return nil }
        func list<T>(_ k: String, _ make: ([String: Any]) -> T?) -> [T] {
            (o[k] as? [Any] ?? []).compactMap { ($0 as? [String: Any]).flatMap(make) }
        }
        return OLTControlSchema(format: format, version: str(o["version"]), root: str(o["root"]),
                                params: list("params", Param.init), tables: list("tables", Table.init),
                                operations: list("operations", Command.init))
    }

    /// The schema stored with the snapshot (`ControlSchema`), when its
    /// version matches `ControlSchemaVersion`. Parsed once, with the
    /// snapshot, off the main actor (`OLTOverview.schema`).
    public static func inline(_ olt: OLTOverview) -> OLTControlSchema? { olt.schema }

    static func inline(values: [String: String], version want: String) -> OLTControlSchema? {
        guard let s = parse(values[OLTOverview.prefix + "ControlSchema"]) else { return nil }
        return want.isEmpty || (s.version ?? "").isEmpty || s.version == want ? s : nil
    }

    public func commandSupported(_ path: String) -> Bool? {
        operations.first { $0.path == path }.map { $0.supported ?? true }
    }

    /// The web's `oltCommandInputPath`.
    public static func inputPath(_ command: String, _ name: String) -> String {
        (command.hasSuffix("()") ? String(command.dropLast(2)) : command) + "." + name
    }
}

/// One page section of the controls panel: its values, tables and
/// commands (the web's `OltControlSection`).
public struct OLTControlSection: Sendable, Equatable, Identifiable {
    public struct TableRows: Sendable, Equatable, Identifiable {
        public var id: String { def.path }
        public var def: OLTControlSchema.Table
        public var columns: [OLTControlSchema.Param]
        public var rows: [WUSPTableRow]
    }

    public var id: String { group + "\u{0}" + section + "\u{0}" + page }
    public var group: String
    public var section: String
    public var page: String
    public var fields: [OLTControlSchema.Param]
    public var tables: [TableRows]
    public var commands: [OLTControlSchema.Command]
    /// Read-only values with no schema entry (raw groups).
    public var raw: [WUSPParam] = []

    /// The section's name, else the last part of the OLT page it came from
    /// (`/device/snmp/group` → "group"), else the group.
    public var title: String {
        if !section.isEmpty { return section }
        if let last = page.split(separator: "/").last, !last.isEmpty { return String(last) }
        return group
    }
}

public struct OLTControlGroup: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    public var sections: [OLTControlSection]
}

public enum OLTControls {
    /// Groups the agent keeps for itself (never shown).
    public static let internalRoots: Set<String> = ["PageCache", "WebBudget"]
    /// Roots the Fiber tab already presents (ports, ONUs, logs, profiles).
    static let curatedRoots: Set<String> = ["PONPort", "ONU", "Alarms", "Syslog", "LineProfile", "ProvisionedONU"]

    /// The web's `oltControlGroups` + the values no schema entry covers
    /// (`oltModelGroups` / `oltRawGroups`). Without a schema every value is
    /// shown read-only, grouped by its first path segment.
    public static func groups(schema: OLTControlSchema?, values: [String: String], prefixes: [String]? = nil) -> [OLTControlGroup] {
        let root = OLTOverview.prefix
        func inScope(_ path: String) -> Bool {
            guard let prefixes else { return true }
            return prefixes.contains { path.hasPrefix(root + $0) }
        }
        var sections: [String: OLTControlSection] = [:]
        var order: [String] = []
        func at(_ g: String?, _ s: String?, _ p: String?) -> String {
            let key = (g ?? "System") + "\u{0}" + (s ?? "") + "\u{0}" + (p ?? "")
            if sections[key] == nil {
                sections[key] = OLTControlSection(group: (g?.isEmpty == false ? g! : "System"), section: s ?? "", page: p ?? "",
                                                  fields: [], tables: [], commands: [])
                order.append(key)
            }
            return key
        }
        var known = Set<String>()
        if let schema {
            let results = Set(schema.operations.flatMap { ($0.outputs ?? []).compactMap(\.path) })
            let counts = Set(schema.tables.compactMap(\.countParam))
            let tables = schema.tables.filter { $0.page != nil && inScope($0.path) }
            let tablePaths = Set(tables.map(\.path))
            var columns: [String: [OLTControlSchema.Param]] = [:]
            for p in schema.params where p.page != nil && !results.contains(p.path) && !counts.contains(p.path) {
                if let t = p.table {
                    if tablePaths.contains(t) { columns[t, default: []].append(p) }
                    continue
                }
                // A value the device reported, or a write-only control.
                guard inScope(p.path), values[p.path] != nil || p.access == "writeOnly" else { continue }
                known.insert(p.path)
                sections[at(p.group, p.section, p.page)]!.fields.append(p)
            }
            for t in tables {
                let base = t.path.hasSuffix("{i}.") ? String(t.path.dropLast(4)) : t.path
                let rows = WUSPTable.rows(values, base)
                for r in rows { for leaf in r.cells.keys { known.insert(r.prefix + leaf) } }
                guard !rows.isEmpty || t.addable == true else { continue }
                sections[at(t.group, t.section, t.page)]!.tables.append(.init(def: t, columns: columns[t.path] ?? [], rows: rows))
            }
            for c in schema.operations where c.page != nil && (c.supported ?? true) && inScope(c.path) {
                sections[at(c.group, c.section, c.page)]!.commands.append(c)
            }
        }
        // Values no schema entry covers: read-only, by root.
        let modelled = Set((schema?.params ?? []).map { $0.path.replacingOccurrences(of: ".{i}.", with: ".#.") })
        var rest: [String: [WUSPParam]] = [:]
        for (path, value) in values where path.hasPrefix(root) && inScope(path) && !known.contains(path) {
            let leaf = path.dropFirst(root.count)
            let first = leaf.split(separator: ".").first.map(String.init) ?? ""
            guard leaf.contains("."), !internalRoots.contains(first), !curatedRoots.contains(first),
                  first != "ControlSchema" else { continue }
            if modelled.contains(numberless(path)) { continue }
            rest[first, default: []].append(WUSPParam(path, value))
        }
        for name in rest.keys.sorted() {
            let rows = rest[name]!.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            let key = at(name, "", "")
            sections[key]!.raw += rows
        }
        var groups: [OLTControlGroup] = []
        for key in order {
            guard let s = sections[key], !s.fields.isEmpty || !s.tables.isEmpty || !s.commands.isEmpty || !s.raw.isEmpty else { continue }
            if let i = groups.firstIndex(where: { $0.name == s.group }) {
                groups[i].sections.append(s)
            } else {
                groups.append(OLTControlGroup(name: s.group, sections: [s]))
            }
        }
        return groups.filter { !internalRoots.contains($0.name) }
    }

    static func numberless(_ path: String) -> String {
        path.split(separator: ".", omittingEmptySubsequences: false)
            .map { !$0.isEmpty && $0.allSatisfy(\.isNumber) ? "#" : String($0) }
            .joined(separator: ".")
    }

    /// What is wrong with a value for this control, nil when it may be sent
    /// (the web's `controlProblem`): required, number range, length, choice
    /// and pattern.
    public static func problem(type: String?, required: Bool, choices: [String]?, min: Double?, max: Double?,
                               minLength: Int?, maxLength: Int?, pattern: String?, value: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespaces)
        if v.isEmpty { return required ? "required" : nil }
        if let choices, !choices.isEmpty, !choices.contains(v) { return "choice" }
        let t = (type ?? "").lowercased()
        if ["int", "integer", "unsignedint", "unsignedlong", "long", "number", "decimal", "float"].contains(t) || min != nil || max != nil {
            if t.contains("int") || t == "long" || t == "unsignedlong" {
                guard Int64(v) != nil else { return "number" }
            }
            guard let n = Double(v) else { return "number" }
            if let min, n < min { return "range" }
            if let max, n > max { return "range" }
        }
        if t == "boolean" || t == "bool", !["true", "false", "1", "0"].contains(v.lowercased()) { return "choice" }
        if let maxLength, v.count > maxLength { return "length" }
        if let minLength, v.count < minLength { return "length" }
        if let pattern, !pattern.isEmpty, let re = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$"),
           re.firstMatch(in: v, range: NSRange(v.startIndex..., in: v)) == nil { return "pattern" }
        return nil
    }

    public static func problem(_ p: OLTControlSchema.Param, _ value: String) -> String? {
        problem(type: p.type, required: false, choices: p.enum, min: p.min, max: p.max, minLength: p.minLength,
                maxLength: p.maxLength, pattern: p.pattern, value: value)
    }

    public static func problem(_ a: OLTControlSchema.Arg, _ value: String) -> String? {
        problem(type: a.type, required: a.required ?? false, choices: a.enum, min: a.min, max: a.max, minLength: a.minLength,
                maxLength: a.maxLength, pattern: a.pattern, value: value)
    }

    /// A command's inputs as Operate params: only the filled ones, at their
    /// schema path or `<command>.<name>`.
    public static func inputs(_ c: OLTControlSchema.Command, _ values: [String: String]) -> [WUSPParam] {
        (c.inputs ?? []).compactMap { a in
            let v = (values[a.name] ?? "").trimmingCharacters(in: .whitespaces)
            guard !v.isEmpty else { return nil }
            return WUSPParam(OLTControlSchema.inputPath(c.path, a.name), v)
        }
    }

    /// The word a destructive OLT command asks to be typed.
    public static let typedWord = "CONFIRM"
}

/// The OLT settings cards (web: SettingsOlt*.svelte). Each card is the
/// controls panel scoped to its part of the model, so every value, table
/// and command the agent offers there is reachable with the same limits
/// and confirmations.
public enum OLTSettingsCard: String, Sendable, CaseIterable, Identifiable {
    case system, onboarding, ports, vlans, protection, management
    public var id: String { rawValue }

    /// Path prefixes under `Device.WUSP_OLT.`.
    public var prefixes: [String] {
        switch self {
        case .system: return ["System.", "Enable", "AutoSave", "SaveConfig", "Reboot", "BackupConfig", "RestoreConfig", "FactoryRestore"]
        case .onboarding: return ["PON."]
        case .ports: return ["Switching.Port.", "Switching.MAC.", "Security."]
        case .vlans: return ["Network.QVLAN", "Switching.VLAN."]
        case .protection: return ["Switching.DHCPSnoop", "Switching.IGMP", "Switching.Loop", "Switching.STP"]
        case .management: return ["Management."]
        }
    }

    public var symbol: String {
        switch self {
        case .system: return "server.rack"
        case .onboarding: return "person.badge.plus"
        case .ports: return "cable.connector"
        case .vlans: return "square.stack.3d.up"
        case .protection: return "shield.lefthalf.filled"
        case .management: return "gearshape.2"
        }
    }

    /// The system card's own commands (SettingsOlt.svelte).
    public static let systemCommands = ["SaveConfig", "Reboot", "BackupConfig", "RestoreConfig", "FactoryRestore"]
}
