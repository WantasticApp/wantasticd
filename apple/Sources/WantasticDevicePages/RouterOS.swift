import Foundation
import Observation
import WantasticKit

// The RouterOS API workspace (the web's DeviceRouterOS.svelte and
// shared/store/routeros.ts): the router's identity and resources, its 24
// record tables, adding / editing / deleting records, and saving API access.
// The web drives this over a `routeros_stream` WebSocket session with a 22 s
// background refresh; the native app uses the same hub service's unary
// methods (`RouterOSService` GetOverview, ConfigureAccess, ListResource,
// AddResource, UpdateResource, DeleteResource) and loads only on open, a tab
// click or Refresh.

/// The hub's `RouterOSResource` enum, in the web's menu order.
public enum RouterOSResource: Int, Sendable, CaseIterable, Identifiable, Hashable {
    case addresses = 1, routes, firewall, packages, files, wireless, tr069, bridge, interfaces, dhcp, dns, services,
         users, queues, vpn, routing, certificates, logs, scripts, scheduler, snmp, containers, neighbors, health

    public var id: Int { rawValue }

    /// The web's resource key (`ui.routeros.resource.<key>`).
    public var key: String {
        switch self {
        case .addresses: return "addresses"
        case .routes: return "routes"
        case .firewall: return "firewall"
        case .packages: return "packages"
        case .files: return "files"
        case .wireless: return "wireless"
        case .tr069: return "tr069"
        case .bridge: return "bridge"
        case .interfaces: return "interfaces"
        case .dhcp: return "dhcp"
        case .dns: return "dns"
        case .services: return "services"
        case .users: return "users"
        case .queues: return "queues"
        case .vpn: return "vpn"
        case .routing: return "routing"
        case .certificates: return "certificates"
        case .logs: return "logs"
        case .scripts: return "scripts"
        case .scheduler: return "scheduler"
        case .snmp: return "snmp"
        case .containers: return "containers"
        case .neighbors: return "neighbors"
        case .health: return "health"
        }
    }

    /// The protojson enum name the hub replies with.
    public var wireName: String {
        switch self {
        case .addresses: return "ROUTEROS_RESOURCE_IP_ADDRESSES"
        case .tr069: return "ROUTEROS_RESOURCE_TR069_CLIENT"
        default: return "ROUTEROS_RESOURCE_" + key.uppercased()
        }
    }

    public init?(wire: Any?) {
        switch wire {
        case let n as NSNumber: self.init(rawValue: n.intValue)
        case let s as String:
            if let n = Int(s) { self.init(rawValue: n); return }
            guard let match = Self.allCases.first(where: { $0.wireName == s }) else { return nil }
            self = match
        default: return nil
        }
    }

    /// The web's menu order (DeviceRouterOS.svelte `resources`).
    public static let menuOrder: [RouterOSResource] = [
        .interfaces, .addresses, .routes, .bridge, .wireless, .neighbors, .dhcp, .dns, .firewall, .services, .users,
        .queues, .vpn, .routing, .packages, .files, .tr069, .certificates, .logs, .scripts, .scheduler, .snmp,
        .containers, .health,
    ]

    public var symbol: String {
        switch self {
        case .interfaces: return "point.3.connected.trianglepath.dotted"
        case .addresses: return "number"
        case .routes, .routing: return "arrow.triangle.branch"
        case .bridge: return "rectangle.connected.to.line.below"
        case .wireless: return "wifi"
        case .neighbors: return "dot.radiowaves.left.and.right"
        case .dhcp, .dns: return "server.rack"
        case .firewall: return "flame"
        case .services: return "switch.2"
        case .users: return "person.2"
        case .queues: return "line.3.horizontal.decrease"
        case .vpn: return "lock.shield"
        case .packages: return "shippingbox"
        case .files: return "doc"
        case .tr069: return "antenna.radiowaves.left.and.right"
        case .certificates: return "checkmark.seal"
        case .logs: return "text.alignleft"
        case .scripts: return "chevron.left.forwardslash.chevron.right"
        case .scheduler: return "calendar.badge.clock"
        case .snmp: return "chart.bar.doc.horizontal"
        case .containers: return "cube"
        case .health: return "heart.text.square"
        }
    }
}

public struct RouterOSCapability: Sendable, Equatable {
    public var candidate = false
    public var apiReady = false
    public var apiPort: Int?
    public var apiTLS = false
    public var lastValidated: Date?
    public var lastError: String?
    public var hasSavedWinbox = false
    public var hasSavedAccess = false
    public var credentialSource: String?
    public var preferredUsername: String?

    public init() {}

    init?(json: Any?) {
        guard let o = json as? [String: Any] else { return nil }
        candidate = o["candidate"] as? Bool ?? false
        apiReady = o["api_ready"] as? Bool ?? false
        apiPort = (o["api_port"] as? NSNumber)?.intValue
        apiTLS = o["api_tls"] as? Bool ?? false
        lastValidated = RouterOSRPC.timestamp(o["last_validated"])
        lastError = RouterOSRPC.nonEmpty(o["last_error"])
        hasSavedWinbox = o["has_saved_winbox"] as? Bool ?? false
        hasSavedAccess = o["has_saved_access"] as? Bool ?? false
        credentialSource = RouterOSRPC.nonEmpty(o["credential_source"])
        preferredUsername = RouterOSRPC.nonEmpty(o["preferred_username"])
    }
}

public struct RouterOSIdentity: Sendable, Equatable {
    public var identity: String?
    public var version: String?
    public var boardName: String?
    public var model: String?
    public var platform: String?
    public var architecture: String?
    public var cpu: String?
}

public struct RouterOSRecord: Sendable, Equatable, Identifiable {
    public var id: String
    public var fields: [String: String]

    public init(id: String, fields: [String: String]) {
        self.id = id
        self.fields = fields
    }

    /// A record the hub gave no RouterOS `.id` for can't be edited or deleted.
    public var isAddressable: Bool { !id.hasPrefix("#") }

    /// Fields a person reads and edits (the web hides `__` keys).
    public var visibleFields: [(key: String, value: String)] {
        fields.filter { !$0.key.hasPrefix("__") }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// A record matches the search when its id or any "key value" does.
    public func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return true }
        if id.lowercased().contains(q) { return true }
        return fields.contains { "\($0.key) \($0.value)".lowercased().contains(q) }
    }
}

public struct RouterOSOverview: Sendable, Equatable {
    public var capability = RouterOSCapability()
    public var identity = RouterOSIdentity()
    public var systemResource: [String: String] = [:]
    public var routerboard: [String: String] = [:]
}

/// One resource table as read.
public struct RouterOSTable: Sendable, Equatable {
    public var records: [RouterOSRecord]
    public var observedAt: Date?
    /// The hub served its stored copy without contacting the router.
    public var cached: Bool
}

/// Request bodies and reply decoding (protojson with proto names: enums as
/// names, timestamps as RFC 3339, zero fields omitted).
public enum RouterOSRPC {
    public static let service = "RouterOSService"
    /// The hub gives every RouterOS call 20 s; the web waits 25 s for access.
    public static let timeout: Duration = .seconds(25)

    static func nonEmpty(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty else { return nil }
        return s
    }

    /// A Timestamp as RFC 3339 text or `{seconds, nanos}`.
    static func timestamp(_ v: Any?) -> Date? {
        switch v {
        case let s as String: return FlexDate.parse(s)
        case let o as [String: Any]:
            let seconds: Double
            switch o["seconds"] {
            case let n as NSNumber: seconds = n.doubleValue
            case let t as String: seconds = Double(t) ?? 0
            default: seconds = 0
            }
            return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
        default: return nil
        }
    }

    static func stringMap(_ v: Any?) -> [String: String] {
        guard let o = v as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, value) in o {
            switch value {
            case let s as String: out[k] = s
            case let n as NSNumber: out[k] = n.stringValue
            default: continue
            }
        }
        return out
    }

    static func check(_ o: [String: Any], fallback: String) throws {
        if o["success"] as? Bool != true {
            throw ConsoleError.refused(nonEmpty(o["error"]) ?? fallback)
        }
    }

    // MARK: Requests

    public static func overviewRequest(peerID: String) throws -> Data {
        try WUSPRPC.encode(["peer_id": peerID, "account_id": ""])
    }

    public static func configureAccessRequest(peerID: String, username: String, password: String, port: Int?,
                                              useTLS: Bool, useSavedWinbox: Bool) throws -> Data {
        try WUSPRPC.encode(["peer_id": peerID, "account_id": "",
                            "username": useSavedWinbox ? "" : username, "password": useSavedWinbox ? "" : password,
                            "port": port ?? 0, "use_tls": useTLS, "use_saved_winbox": useSavedWinbox])
    }

    public static func listRequest(peerID: String, resource: RouterOSResource, cachedOnly: Bool = false) throws -> Data {
        try WUSPRPC.encode(["peer_id": peerID, "account_id": "", "resource": resource.rawValue, "cached_only": cachedOnly])
    }

    public static func mutateRequest(peerID: String, resource: RouterOSResource, id: String = "",
                                     fields: [String: String]) throws -> Data {
        try WUSPRPC.encode(["peer_id": peerID, "account_id": "", "resource": resource.rawValue, "id": id, "fields": fields])
    }

    public static func deleteRequest(peerID: String, resource: RouterOSResource, id: String) throws -> Data {
        try WUSPRPC.encode(["peer_id": peerID, "account_id": "", "resource": resource.rawValue, "id": id])
    }

    // MARK: Replies

    /// GetOverview. A router without saved access answers `success: false`
    /// with its capability: that is "access required", not a failure.
    public static func decodeOverview(_ data: Data) throws -> (RouterOSOverview, error: String?) {
        let o = try WUSPRPC.object(data)
        var r = RouterOSOverview()
        r.capability = RouterOSCapability(json: o["capability"]) ?? RouterOSCapability()
        if let i = o["identity"] as? [String: Any] {
            r.identity = RouterOSIdentity(identity: nonEmpty(i["identity"]), version: nonEmpty(i["version"]),
                                          boardName: nonEmpty(i["board_name"]), model: nonEmpty(i["model"]),
                                          platform: nonEmpty(i["platform"]), architecture: nonEmpty(i["architecture"]),
                                          cpu: nonEmpty(i["cpu"]))
        }
        r.systemResource = stringMap(o["system_resource"])
        r.routerboard = stringMap(o["routerboard"])
        let error = o["success"] as? Bool == true ? nil : (nonEmpty(o["error"]) ?? (r.capability.apiReady ? "Overview failed" : nil))
        return (r, error)
    }

    public static func decodeConfigureAccess(_ data: Data) throws -> RouterOSCapability {
        let o = try WUSPRPC.object(data)
        try check(o, fallback: "Access could not be verified")
        return RouterOSCapability(json: o["capability"]) ?? RouterOSCapability()
    }

    public static func decodeList(_ data: Data) throws -> RouterOSTable {
        let o = try WUSPRPC.object(data)
        let records = (o["records"] as? [[String: Any]] ?? []).enumerated().map { i, row in
            RouterOSRecord(id: nonEmpty(row["id"]) ?? "#\(i)", fields: stringMap(row["fields"]))
        }
        if o["success"] as? Bool != true, records.isEmpty {
            throw ConsoleError.refused(nonEmpty(o["error"]) ?? "Load failed")
        }
        return RouterOSTable(records: records, observedAt: timestamp(o["observed_at"]), cached: o["cached"] as? Bool ?? false)
    }

    public static func decodeMutation(_ data: Data, fallback: String) throws {
        try check(try WUSPRPC.object(data), fallback: fallback)
    }

    /// Table columns: up to eight visible keys, common identity keys first
    /// (the web takes the first eight it meets; protojson sorts map keys).
    public static func columns(_ records: [RouterOSRecord], limit: Int = 8) -> [String] {
        let preferred = ["name", "address", "dst-address", "interface", "gateway", "network", "type", "mac-address",
                         "comment", "disabled", "running", "time", "topics", "message"]
        var seen = Set<String>()
        for r in records { for k in r.fields.keys where !k.hasPrefix("__") { seen.insert(k) } }
        var out = preferred.filter { seen.contains($0) }
        out += seen.subtracting(out).sorted()
        return Array(out.prefix(limit))
    }
}

/// The record editor's rows → the fields to send (the web's saveEditor). An
/// edit sends only what changed, so read-only RouterOS properties that came
/// with the record ("running", "dynamic") are never written back.
public enum RouterOSEditor {
    public struct Row: Sendable, Equatable, Identifiable {
        public var id = UUID()
        public var key: String
        public var value: String
        public init(key: String = "", value: String = "") {
            self.key = key
            self.value = value
        }
    }

    public enum Problem: Error, Equatable {
        case noFields
        case noChanges
    }

    public static func rows(for record: RouterOSRecord?) -> [Row] {
        let rows = record?.visibleFields.map { Row(key: $0.key, value: $0.value) } ?? []
        return rows.isEmpty ? [Row()] : rows
    }

    public static func fields(_ rows: [Row], original: RouterOSRecord?) -> Result<[String: String], Problem> {
        var fields: [String: String] = [:]
        for r in rows {
            let k = r.key.trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { fields[k] = r.value }
        }
        guard !fields.isEmpty else { return .failure(.noFields) }
        guard let original else { return .success(fields) }
        let changed = fields.filter { original.fields[$0.key] != $0.value }
        return changed.isEmpty ? .failure(.noChanges) : .success(changed)
    }
}

extension DeviceAPI {
    public func routerOSOverview(peerID: String) async throws -> (RouterOSOverview, error: String?) {
        let data = try await rpc(RouterOSRPC.service, "GetOverview", json: try RouterOSRPC.overviewRequest(peerID: peerID),
                                 timeout: RouterOSRPC.timeout)
        return try RouterOSRPC.decodeOverview(data)
    }

    public func routerOSConfigureAccess(peerID: String, username: String, password: String, port: Int?, useTLS: Bool,
                                        useSavedWinbox: Bool) async throws -> RouterOSCapability {
        let body = try RouterOSRPC.configureAccessRequest(peerID: peerID, username: username, password: password, port: port,
                                                          useTLS: useTLS, useSavedWinbox: useSavedWinbox)
        return try RouterOSRPC.decodeConfigureAccess(try await rpc(RouterOSRPC.service, "ConfigureAccess", json: body,
                                                                   timeout: RouterOSRPC.timeout))
    }

    public func routerOSList(peerID: String, resource: RouterOSResource, cachedOnly: Bool = false) async throws -> RouterOSTable {
        let body = try RouterOSRPC.listRequest(peerID: peerID, resource: resource, cachedOnly: cachedOnly)
        return try RouterOSRPC.decodeList(try await rpc(RouterOSRPC.service, "ListResource", json: body, timeout: RouterOSRPC.timeout))
    }

    public func routerOSAdd(peerID: String, resource: RouterOSResource, fields: [String: String]) async throws {
        let body = try RouterOSRPC.mutateRequest(peerID: peerID, resource: resource, fields: fields)
        try RouterOSRPC.decodeMutation(try await rpc(RouterOSRPC.service, "AddResource", json: body, timeout: RouterOSRPC.timeout),
                                       fallback: "Add failed")
    }

    public func routerOSUpdate(peerID: String, resource: RouterOSResource, id: String, fields: [String: String]) async throws {
        let body = try RouterOSRPC.mutateRequest(peerID: peerID, resource: resource, id: id, fields: fields)
        try RouterOSRPC.decodeMutation(try await rpc(RouterOSRPC.service, "UpdateResource", json: body, timeout: RouterOSRPC.timeout),
                                       fallback: "Update failed")
    }

    public func routerOSDelete(peerID: String, resource: RouterOSResource, id: String) async throws {
        let body = try RouterOSRPC.deleteRequest(peerID: peerID, resource: resource, id: id)
        try RouterOSRPC.decodeMutation(try await rpc(RouterOSRPC.service, "DeleteResource", json: body, timeout: RouterOSRPC.timeout),
                                       fallback: "Delete failed")
    }
}

/// The RouterOS workspace's state. Loads the overview when it opens, a
/// table when it is chosen (once; again only from Refresh), and re-reads a
/// table after a change. No timers.
@MainActor
@Observable
public final class RouterOSWorkspaceModel {
    public enum Notice: Sendable, Equatable { case added, updated, deleted, accessSaved }

    public let peerID: String
    public private(set) var overview: RouterOSOverview?
    public private(set) var loadingOverview = false
    public private(set) var tables: [RouterOSResource: RouterOSTable] = [:]
    public private(set) var tableErrors: [RouterOSResource: String] = [:]
    public private(set) var loading: Set<RouterOSResource> = []
    public private(set) var savingAccess = false
    public private(set) var working = false
    public var selected: RouterOSResource = .interfaces
    public var search = ""
    public var error: String?
    public var notice: Notice?

    @ObservationIgnored private let api: any DeviceAPI

    public init(peerID: String, api: any DeviceAPI) {
        self.peerID = peerID
        self.api = api
    }

    public var accessReady: Bool { overview?.capability.apiReady ?? false }

    public var records: [RouterOSRecord] {
        (tables[selected]?.records ?? []).filter { $0.matches(search) }
    }

    public var columns: [String] { RouterOSRPC.columns(records) }

    public func count(_ r: RouterOSResource) -> Int? { tables[r]?.records.count }

    public func open() async {
        guard overview == nil else { return }
        await loadOverview()
        if accessReady { await load(selected) }
    }

    public func choose(_ r: RouterOSResource) async {
        selected = r
        search = ""
        if accessReady, tables[r] == nil { await load(r) }
    }

    public func refresh() async {
        await loadOverview()
        if accessReady { await load(selected) }
    }

    func loadOverview() async {
        loadingOverview = true
        defer { loadingOverview = false }
        do {
            let (o, message) = try await api.routerOSOverview(peerID: peerID)
            overview = o
            error = message
        } catch {
            self.error = DevicePageModel.message(error)
        }
    }

    public func load(_ r: RouterOSResource) async {
        guard !loading.contains(r) else { return }
        loading.insert(r)
        defer { loading.remove(r) }
        do {
            tables[r] = try await api.routerOSList(peerID: peerID, resource: r)
            tableErrors[r] = nil
        } catch {
            tableErrors[r] = DevicePageModel.message(error)
        }
    }

    public func configureAccess(username: String, password: String, port: Int?, useTLS: Bool, useSavedWinbox: Bool) async -> Bool {
        savingAccess = true
        defer { savingAccess = false }
        do {
            let capability = try await api.routerOSConfigureAccess(peerID: peerID, username: username, password: password,
                                                                   port: port, useTLS: useTLS, useSavedWinbox: useSavedWinbox)
            var o = overview ?? RouterOSOverview()
            o.capability = capability
            overview = o
            error = nil
            notice = .accessSaved
            await loadOverview()
            if accessReady { await load(selected) }
            return true
        } catch {
            self.error = DevicePageModel.message(error)
            return false
        }
    }

    public func add(_ fields: [String: String]) async -> Bool {
        await mutate(.added) { try await self.api.routerOSAdd(peerID: self.peerID, resource: self.selected, fields: fields) }
    }

    public func update(id: String, fields: [String: String]) async -> Bool {
        await mutate(.updated) {
            try await self.api.routerOSUpdate(peerID: self.peerID, resource: self.selected, id: id, fields: fields)
        }
    }

    public func delete(id: String) async -> Bool {
        await mutate(.deleted) { try await self.api.routerOSDelete(peerID: self.peerID, resource: self.selected, id: id) }
    }

    private func mutate(_ done: Notice, _ call: @escaping @MainActor () async throws -> Void) async -> Bool {
        guard !working else { return false }
        working = true
        defer { working = false }
        do {
            try await call()
            error = nil
            notice = done
            await load(selected)
            return true
        } catch {
            self.error = DevicePageModel.message(error)
            return false
        }
    }
}
