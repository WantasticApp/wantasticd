import Foundation
import WantasticKit

/// A device's stored WUSP data model (`device_snapshot`): a flat
/// path → value store, the port of the web console's `parseSnapshot`
/// (shared/store/wusp.ts). Values are kept as text, as the web does; the
/// typed readers below convert on access.
public struct WUSPSnapshot: Sendable, Equatable {
    /// The web's caps: a malformed vendor field never takes the page down.
    public static let maxFields = 20_000
    public static let maxPathLength = 1024
    public static let maxValueLength = 1_000_000

    public private(set) var values: [String: String]
    /// Each path's `access` ("readOnly", "readWrite", "writeOnly") when the
    /// snapshot row or `GetSupportedDM` reports it. Write controls show only
    /// for writable paths, as the web's `writable(map, path)`.
    public private(set) var access: [String: String] = [:]

    public init(values: [String: String] = [:], access: [String: String] = [:]) {
        self.access = access
        self.values = values
    }

    public var isEmpty: Bool { values.isEmpty }
    public var count: Int { values.count }

    /// Parses `device_snapshot`: JSON `[{path, value}]`, either as text or as
    /// the base64 protojson sends for a `bytes` field. Invalid rows are
    /// dropped; the rest stays usable.
    public static func parse(_ raw: String?) -> WUSPSnapshot {
        guard let raw else { return WUSPSnapshot() }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return WUSPSnapshot() }
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            return parse(data: Data(trimmed.utf8))
        }
        guard let data = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters) else {
            return WUSPSnapshot()
        }
        return parse(data: data)
    }

    public static func parse(data: Data) -> WUSPSnapshot {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return WUSPSnapshot() }
        var values: [String: String] = [:]
        var access: [String: String] = [:]
        for item in array.prefix(maxFields) {
            guard let field = item as? [String: Any], let rawPath = field["path"] as? String else { continue }
            let path = rawPath.trimmingCharacters(in: .whitespaces)
            guard isValidPath(path) else { continue }
            let value: String
            switch field["value"] {
            case nil, is NSNull: value = ""
            case let s as String: value = s
            case let n as NSNumber:
                // JSONSerialization gives booleans as NSNumber too.
                if CFGetTypeID(n) == CFBooleanGetTypeID() {
                    value = n.boolValue ? "true" : "false"
                } else {
                    value = n.stringValue
                }
            default: continue
            }
            guard value.count <= maxValueLength else { continue }
            values[path] = value
            if let a = field["access"] as? String, ["readOnly", "readWrite", "writeOnly"].contains(a) {
                access[path] = a
            }
        }
        return WUSPSnapshot(values: values, access: access)
    }

    /// `Device(.name|.index)+.?`, as the web's SNAPSHOT_PATH.
    static func isValidPath(_ path: String) -> Bool {
        guard !path.isEmpty, path.count <= maxPathLength, path.hasPrefix("Device.") else { return false }
        let parts = path.split(separator: ".", omittingEmptySubsequences: false)
        for (i, part) in parts.enumerated() {
            if i == 0 { continue }
            if part.isEmpty { return i == parts.count - 1 && i > 1 }
            if part.allSatisfy(\.isNumber) { continue }
            guard let first = part.unicodeScalars.first,
                  CharacterSet.letters.contains(first) || first == "_" else { return false }
            let ok = part.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-"
            }
            if !ok { return false }
        }
        return parts.count > 1
    }

    // MARK: Reading

    public subscript(path: String) -> String? { values[path] }

    /// The value, nil when absent or blank.
    public func string(_ path: String) -> String? {
        guard let v = values[path]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }

    public func int(_ path: String) -> Int? {
        guard let v = string(path) else { return nil }
        if let i = Int(v) { return i }
        if let d = Double(v), d.isFinite { return Int(d) }
        return nil
    }

    public func int64(_ path: String) -> Int64? {
        guard let v = string(path) else { return nil }
        if let i = Int64(v) { return i }
        if let d = Double(v), d.isFinite { return Int64(d) }
        return nil
    }

    public func double(_ path: String) -> Double? {
        guard let v = string(path), let d = Double(v), d.isFinite else { return nil }
        return d
    }

    public func bool(_ path: String) -> Bool? {
        switch string(path)?.lowercased() {
        case "true", "1", "yes", "up", "enabled": return true
        case "false", "0", "no", "down", "disabled": return false
        default: return nil
        }
    }

    /// A dateTime (RFC 3339) or Unix seconds.
    public func date(_ path: String) -> Date? {
        guard let v = string(path) else { return nil }
        if let seconds = Double(v), seconds > 0 {
            return Date(timeIntervalSince1970: seconds > 1e12 ? seconds / 1000 : seconds)
        }
        if v.hasPrefix("0001-") { return nil }
        return FlexDate.parse(v)
    }

    /// Whether any path starts with `prefix`.
    public func has(_ prefix: String) -> Bool {
        values.keys.contains { $0.hasPrefix(prefix) }
    }

    /// The instance numbers under a multi-instance table, sorted
    /// (`"Device.WiFi.Radio."` → [1, 2]).
    public func instances(_ prefix: String) -> [Int] {
        var found = Set<Int>()
        for key in values.keys where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count)
            guard let dot = rest.firstIndex(of: "."), let n = Int(rest[rest.startIndex..<dot]) else { continue }
            found.insert(n)
        }
        return found.sorted()
    }

    /// The paths under `prefix`, sorted (the data-model outline).
    public func paths(under prefix: String) -> [String] {
        values.keys.filter { $0.hasPrefix(prefix) }.sorted()
    }

    /// Only the subtree under `prefix` (the Devices list keeps just the
    /// remote-access paths of each device).
    public func subtree(_ prefix: String) -> WUSPSnapshot {
        WUSPSnapshot(values: values.filter { $0.key.hasPrefix(prefix) },
                     access: access.filter { $0.key.hasPrefix(prefix) })
    }

    // MARK: Writing

    /// The web's `isWritableAccess`: "readWrite" or "writeOnly".
    public func isWritable(_ path: String) -> Bool {
        guard !path.isEmpty, let a = access[path] else { return false }
        return a == "readWrite" || a == "writeOnly"
    }

    /// The web's `mergeSnapshotAccess`: a path without its own access takes
    /// the supported data model's, by exact path or by its `{i}` template.
    public func mergingAccess(_ entries: [WUSPSupportedDMEntry]) -> WUSPSnapshot {
        guard !entries.isEmpty else { return self }
        var model: [String: String] = [:]
        for e in entries where !e.isObject && !e.path.isEmpty && !e.access.isEmpty {
            model[e.path] = e.access
        }
        var next = access
        for path in values.keys where next[path] == nil {
            if let a = model[path] ?? model[Self.templatePath(path)] { next[path] = a }
        }
        return WUSPSnapshot(values: values, access: next)
    }

    /// `Device.WiFi.Radio.1.Channel` → `Device.WiFi.Radio.{i}.Channel`.
    public static func templatePath(_ path: String) -> String {
        path.split(separator: ".", omittingEmptySubsequences: false)
            .map { !$0.isEmpty && $0.allSatisfy(\.isNumber) ? "{i}" : String($0) }
            .joined(separator: ".")
    }

    /// A write the device accepted: show the new values at once (the web's
    /// `upsertSnapshotFields`), keeping each path's access.
    public mutating func upsert(_ params: [WUSPParam]) {
        for p in params where Self.isValidPath(p.path) { values[p.path] = p.value }
    }

    /// Drops deleted object instances (`Device.Firewall.Chain.1.Rule.3.`).
    public mutating func remove(prefixes: [String]) {
        for prefix in prefixes where !prefix.isEmpty {
            values = values.filter { !$0.key.hasPrefix(prefix) && $0.key != prefix }
            access = access.filter { !$0.key.hasPrefix(prefix) && $0.key != prefix }
        }
    }
}

/// One device's stored state (`WUSPService.GetDeviceState`'s `state`).
public struct WUSPDeviceState: Sendable, Equatable {
    /// The device's WireGuard public key (the WUSP peer id).
    public var peerID: String
    public var lastSyncAt: Date?
    public var syncError: String
    public var manufacturer: String
    public var productClass: String
    public var serialNumber: String
    public var softwareVersion: String
    public var hardwareVersion: String
    public var wuspStatus: String
    public var snapshot: WUSPSnapshot

    public init(peerID: String, lastSyncAt: Date? = nil, syncError: String = "", manufacturer: String = "",
                productClass: String = "", serialNumber: String = "", softwareVersion: String = "",
                hardwareVersion: String = "", wuspStatus: String = "", snapshot: WUSPSnapshot = WUSPSnapshot()) {
        self.peerID = peerID
        self.lastSyncAt = lastSyncAt
        self.syncError = syncError
        self.manufacturer = manufacturer
        self.productClass = productClass
        self.serialNumber = serialNumber
        self.softwareVersion = softwareVersion
        self.hardwareVersion = hardwareVersion
        self.wuspStatus = wuspStatus
        self.snapshot = snapshot
    }

    /// One state object (protojson with proto names: int64 fields may be
    /// strings, zero fields are omitted, bytes are base64).
    public init?(json: [String: Any]) {
        func text(_ key: String) -> String {
            switch json[key] {
            case let s as String: return s
            case let n as NSNumber: return n.stringValue
            default: return ""
            }
        }
        peerID = text("peer_id")
        if let seconds = Double(text("last_sync_at")), seconds > 0 {
            lastSyncAt = Date(timeIntervalSince1970: seconds)
        } else {
            lastSyncAt = nil
        }
        syncError = text("sync_error")
        manufacturer = text("manufacturer")
        productClass = text("product_class")
        serialNumber = text("serial_number")
        softwareVersion = text("software_version")
        hardwareVersion = text("hardware_version")
        wuspStatus = text("wusp_status")
        switch json["device_snapshot"] {
        case let s as String: snapshot = WUSPSnapshot.parse(s)
        case let a as [Any]:
            let data = (try? JSONSerialization.data(withJSONObject: a)) ?? Data()
            snapshot = WUSPSnapshot.parse(data: data)
        default: snapshot = WUSPSnapshot()
        }
    }

    /// `{"state": {...}}`; nil when the device has no stored state.
    public static func decodeGetReply(_ data: Data) throws -> WUSPDeviceState? {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConsoleError.badReply
        }
        guard let state = object["state"] as? [String: Any] else { return nil }
        return WUSPDeviceState(json: state)
    }

    /// `{"states": [...]}`.
    public static func decodeListReply(_ data: Data) throws -> [WUSPDeviceState] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConsoleError.badReply
        }
        let states = object["states"] as? [[String: Any]] ?? []
        return states.compactMap(WUSPDeviceState.init(json:))
    }
}
