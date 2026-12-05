import Foundation

/// The WUSP Data model tab (the web's DeviceWuspDataModel.svelte): every
/// stored TR-181 parameter, grouped by top-level object, with a search and
/// the web's access filters. Read-only, as on the web.
public enum DataModelBrowser {
    public enum Filter: String, Sendable, CaseIterable, Identifiable {
        case all, writable, readOnly
        public var id: String { rawValue }
    }

    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String { path }
        public var path: String
        /// The path inside its group ("Radio.1.Channel").
        public var leaf: String
        public var value: String
        public var writable: Bool
    }

    public struct Group: Sendable, Equatable, Identifiable {
        public var id: String { name }
        /// "WiFi", "IP", "WUSP_OLT", …
        public var name: String
        public var rows: [Row]
    }

    public struct Totals: Sendable, Equatable {
        public var all: Int
        public var writable: Int
        public var readOnly: Int
    }

    public static func totals(_ s: WUSPSnapshot) -> Totals {
        let writable = s.values.keys.filter { s.isWritable($0) }.count
        return Totals(all: s.count, writable: writable, readOnly: s.count - writable)
    }

    /// The snapshot's paths in natural order. Sort once per snapshot and
    /// pass the result to `browse` (OLT snapshots run to 20 000 paths).
    public static func sortedPaths(_ s: WUSPSnapshot) -> [String] {
        s.values.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public static func groups(_ s: WUSPSnapshot, search: String = "", filter: Filter = .all, limit: Int = 5000) -> [Group] {
        browse(s, search: search, filter: filter, limit: limit).groups
    }

    /// Groups in name order, rows in natural path order. `limit` caps the
    /// rows returned; `truncated` says when matches were left out.
    public static func browse(_ s: WUSPSnapshot, paths sorted: [String]? = nil, search: String = "", filter: Filter = .all,
                              limit: Int = 5000) -> (groups: [Group], truncated: Bool) {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        var byGroup: [String: [Row]] = [:]
        var taken = 0
        var truncated = false
        let paths = sorted ?? sortedPaths(s)
        for path in paths {
            let value = s.values[path] ?? ""
            let writable = s.isWritable(path)
            switch filter {
            case .all: break
            case .writable: if !writable { continue }
            case .readOnly: if writable { continue }
            }
            if !q.isEmpty, !path.lowercased().contains(q), !value.lowercased().contains(q) { continue }
            guard taken < limit else { truncated = true; break }
            let parts = path.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
            let group = parts.count > 1 ? String(parts[1]) : "Device"
            let leaf = parts.count > 2 ? String(parts[2]) : (parts.count > 1 ? String(parts[1]) : path)
            byGroup[group, default: []].append(Row(path: path, leaf: leaf, value: value, writable: writable))
            taken += 1
        }
        return (byGroup.keys.sorted().map { Group(name: $0, rows: byGroup[$0] ?? []) }, truncated)
    }
}
