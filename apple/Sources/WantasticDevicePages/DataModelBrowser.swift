import Foundation

/// The WUSP Data model tab (the web's DeviceWuspDataModel.svelte): every
/// stored TR-181 parameter, grouped by top-level object, with a search and
/// the web's access filters. Read-only, as on the web.
public enum DataModelBrowser {
    public enum Filter: String, Sendable, CaseIterable, Identifiable {
        case all, live, writable, readOnly, objects
        public var id: String { rawValue }
    }

    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String { path }
        public var path: String
        /// The path inside its group ("Radio.1.Channel").
        public var leaf: String
        public var value: String
        public var writable: Bool
        /// An object or table the device supports (from GetSupportedDM).
        public var isObject = false
        /// A value present in the stored snapshot.
        public var isLive = true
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
        public var live = 0
        public var objects = 0
    }

    public static func totals(_ s: WUSPSnapshot, supported: [WUSPSupportedDMEntry] = []) -> Totals {
        let writable = s.values.keys.filter { s.isWritable($0) }.count
        let extra = supported.filter { !$0.isObject && !$0.path.isEmpty && s.values[$0.path] == nil }
        let extraWritable = extra.filter { $0.access == "readWrite" || $0.access == "writeOnly" }.count
        let objects = Set(supported.filter { $0.isObject && !$0.path.isEmpty }.map(\.path)).count
        let values = s.count + extra.count
        return Totals(all: values + objects, writable: writable + extraWritable, readOnly: values - writable - extraWritable,
                      live: s.count, objects: objects)
    }

    /// The web's rows: the supported data model's entries (objects, and
    /// values the device can report but didn't) next to the stored values.
    /// Without GetSupportedDM it is just the snapshot.
    public static func mergedPaths(_ s: WUSPSnapshot, supported: [WUSPSupportedDMEntry]) -> (paths: [String], objects: Set<String>, model: [String: String]) {
        var objects = Set<String>()
        var model: [String: String] = [:]
        for e in supported where !e.path.isEmpty {
            if e.isObject { objects.insert(e.path) } else if s.values[e.path] == nil { model[e.path] = e.access }
        }
        let all = Set(s.values.keys).union(objects).union(model.keys)
        return (all.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, objects, model)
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
                              limit: Int = 5000, objects: Set<String> = [], model: [String: String] = [:]) -> (groups: [Group], truncated: Bool) {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        var byGroup: [String: [Row]] = [:]
        var taken = 0
        var truncated = false
        let paths = sorted ?? sortedPaths(s)
        for path in paths {
            let value = s.values[path] ?? ""
            let isObject = objects.contains(path) && s.values[path] == nil
            let isLive = s.values[path] != nil
            let access = model[path]
            let writable = !isObject && (s.isWritable(path) || access == "readWrite" || access == "writeOnly")
            switch filter {
            case .all: break
            case .live: if !isLive { continue }
            case .writable: if !writable || isObject { continue }
            case .readOnly: if writable || isObject { continue }
            case .objects: if !isObject { continue }
            }
            if !q.isEmpty, !path.lowercased().contains(q), !value.lowercased().contains(q) { continue }
            guard taken < limit else { truncated = true; break }
            let parts = path.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
            let group = parts.count > 1 ? String(parts[1]) : "Device"
            let leaf = parts.count > 2 ? String(parts[2]) : (parts.count > 1 ? String(parts[1]) : path)
            byGroup[group, default: []].append(Row(path: path, leaf: leaf, value: value, writable: writable, isObject: isObject, isLive: isLive))
            taken += 1
        }
        return (byGroup.keys.sorted().map { Group(name: $0, rows: byGroup[$0] ?? []) }, truncated)
    }
}
