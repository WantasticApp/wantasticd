import Foundation
import Observation
import WantasticConsoleAPI
import WantasticKit

/// The device page's tabs (MAC_MAIN_WINDOW.md section 5.2), Phase 1a and
/// the read-only Phase 1b tabs (owner decision M3, option b).
public enum DeviceTab: String, Sendable, CaseIterable, Identifiable, Hashable {
    case overview, interfaces, wifi, cellular, lan, users, firewall, routes, dns, information, tools
    /// The management tabs (DEVICE_PARITY.md): WUSP settings, the TR-181
    /// data model, backups, and the RouterOS API workspace. The Mac shows
    /// them (`DevicePageModel.managementTabs`); iOS does not yet.
    case settings, dataModel, backups, routeros
    /// Round 2 (DEVICE_PARITY.md): the Fiber tab (OLT or ONU), wireless
    /// links, EasyMesh and a read-only WantasticMesh view.
    case fiber, links, easyMesh, wantasticMesh

    public var id: String { rawValue }

    public var symbol: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .interfaces: return "point.3.connected.trianglepath.dotted"
        case .wifi: return "wifi"
        case .cellular: return "antenna.radiowaves.left.and.right"
        case .lan: return "network"
        case .users: return "person.2"
        case .firewall: return "flame"
        case .routes: return "arrow.triangle.branch"
        case .dns: return "server.rack"
        case .information: return "info.circle"
        case .tools: return "wrench.and.screwdriver"
        case .settings: return "slider.horizontal.3"
        case .dataModel: return "list.bullet.indent"
        case .backups: return "clock.arrow.circlepath"
        case .routeros: return "cylinder.split.1x2"
        case .fiber: return "cable.connector.horizontal"
        case .links: return "antenna.radiowaves.left.and.right.circle"
        case .easyMesh: return "point.3.filled.connected.trianglepath.dotted"
        case .wantasticMesh: return "circle.hexagongrid"
        }
    }

    /// The catalog key of the tab's title.
    public var titleKey: String { "tab." + rawValue }
}

/// Everything the tabs read, parsed once from the snapshot.
public struct DeviceData: Sendable, Equatable {
    public var system = DeviceSystem()
    public var interfaces: [DeviceInterface] = []
    public var wifi = WiFiState()
    public var cellular = CellularState()
    public var lan: [LanNeighbor] = []
    public var users = OSUsersState()
    public var routes: [RouteRow] = []
    public var firewall = FirewallState(enabled: nil, type: nil, config: nil, natEnabled: nil, portMappings: 0)
    public var dns = DNSState()
    public var remote: RemoteAccessReport?
    public var settings = WUSPSettings()
    /// Device-recorded Wi-Fi history (charts on the Wi-Fi tab).
    public var wifiHistory = WiFiHistoryRows()
    /// Per-client Wi-Fi metrics (Wi-Fi tab).
    public var wifiStations: [WiFiStationMetrics] = []
    public var olt: OLTOverview?
    public var onu: ONUOverview?
    public var easyMesh: EasyMeshState?
    public var mesh: WMeshState?
    public var fieldCount = 0

    public init() {}

    public static func from(_ s: WUSPSnapshot) -> DeviceData {
        var d = DeviceData()
        d.system = .from(s)
        d.interfaces = DeviceInterface.list(s)
        d.wifi = .from(s)
        d.cellular = .from(s)
        d.lan = LanNeighbor.list(s)
        d.users = .from(s)
        d.routes = RouteRow.list(s)
        d.firewall = .from(s)
        d.dns = .from(s)
        d.remote = RemoteAccessReport.from(s)
        d.settings = .from(s)
        d.wifiHistory = .from(s)
        d.wifiStations = WiFiStationMetrics.list(s)
        d.olt = OLTOverview.from(s).flatMap { $0.isPresent ? $0 : nil }
        d.onu = d.olt == nil ? ONUOverview.from(s).flatMap { $0.isPresent ? $0 : nil } : nil
        d.mesh = WMeshState.from(s).flatMap { $0.installed ? $0 : nil }
        // While wmeshd runs the mesh, EasyMesh is not the control plane.
        let meshActive = d.mesh.map { $0.installed && $0.enabled } ?? false
        d.easyMesh = EasyMeshState.present(s) && !meshActive ? EasyMeshState.from(s) : nil
        d.fieldCount = s.count
        return d
    }
}

/// Which tabs a device shows: only those with data, as the web's
/// visibility rules (`hasLan`, `hasOsUsers`, …). Overview, Information and
/// Tools always show. Stale WUSP data on a RouterOS device (the web's
/// `wuspDataIsStale`) shows no WUSP tabs.
public enum DeviceTabCatalog {
    /// wantasticd re-syncs at least every ten minutes while online.
    public static let staleAfter: TimeInterval = 30 * 60

    public static func tabs(_ data: DeviceData?, stale: Bool, management: Bool = false, routerOS: Bool = false) -> [DeviceTab] {
        guard let data, !stale, data.fieldCount > 0 || !management else {
            guard management else { return [.overview, .information, .tools] }
            return [.overview] + (routerOS ? [.routeros, .links] : []) + [.backups, .information, .tools]
        }
        var tabs: [DeviceTab] = [.overview]
        if !data.interfaces.isEmpty { tabs.append(.interfaces) }
        if !data.wifi.isEmpty { tabs.append(.wifi) }
        if !data.cellular.isEmpty { tabs.append(.cellular) }
        if !data.lan.isEmpty { tabs.append(.lan) }
        if data.users.isPresent { tabs.append(.users) }
        if data.firewall.isPresent { tabs.append(.firewall) }
        if !data.routes.isEmpty { tabs.append(.routes) }
        if data.dns.isPresent { tabs.append(.dns) }
        if management {
            // The web's order: Fiber, then the mesh tabs (DeviceWusp.svelte).
            if data.olt != nil || data.onu != nil { tabs.append(.fiber) }
            if data.mesh != nil { tabs.append(.wantasticMesh) }
            if data.easyMesh != nil { tabs.append(.easyMesh) }
            // Wireless links: any device with Wi-Fi, or a RouterOS workspace.
            if !data.wifi.isEmpty || routerOS { tabs.append(.links) }
            if !data.settings.isEmpty || data.olt != nil || data.onu != nil || data.users.isPresent { tabs.append(.settings) }
            tabs += [.dataModel, .backups]
        }
        tabs += [.information, .tools]
        return tabs
    }

    /// The web's `supportsRouterOSWorkspace`: a MikroTik with no confirmed
    /// WUSP data (a WUSP snapshot is authoritative and hides the workspace).
    public static func supportsRouterOSWorkspace(_ peer: Peer, hasWUSP: Bool) -> Bool {
        guard !hasWUSP else { return false }
        let vendor = (peer.fingerprint?.vendor ?? "").lowercased()
        let family = (peer.fingerprint?.osFamily ?? "").lowercased()
        let apiPort = peer.discoveredPorts.contains {
            let service = $0.service.lowercased()
            return service == "routeros-api" || service == "routeros-api-ssl" || $0.port == 8728 || $0.port == 8729
        }
        return apiPort || family == "routeros" || vendor.contains("mikrotik") || peer.deviceFamily.lowercased() == "routeros"
    }

    /// The web's `wuspDataIsStale`: an online device positively identified
    /// as RouterOS whose WUSP data is older than 30 minutes is not running
    /// wantasticd now.
    public static func isStale(peer: Peer, lastSync: Date?, now: Date = Date()) -> Bool {
        guard peer.isOnline else { return false }
        let vendor = (peer.fingerprint?.vendor ?? "").lowercased()
        let family = (peer.fingerprint?.osFamily ?? "").lowercased()
        let routerOS = family == "routeros" || vendor.contains("mikrotik") || peer.deviceFamily.lowercased() == "routeros"
        guard routerOS else { return false }
        guard let lastSync else { return true }
        return now.timeIntervalSince(lastSync) >= staleAfter
    }

    /// Whether the device runs RouterOS (Winbox, RouterOS overview card).
    public static func isRouterOS(_ peer: Peer) -> Bool {
        let vendor = (peer.fingerprint?.vendor ?? "").lowercased()
        let family = (peer.fingerprint?.osFamily ?? "").lowercased()
        return peer.hasWinbox || family == "routeros" || vendor.contains("mikrotik")
            || peer.deviceFamily.lowercased().contains("routeros")
            || peer.discoveredPorts.contains { $0.port == LaunchTargets.winboxPort || $0.service.lowercased().contains("winbox") }
    }
}

/// The stored snapshot of each device seen this session (the
/// `ResponseCache` pattern): shown at once with its age while a refresh runs.
@MainActor
public final class DeviceStateCache {
    public static let shared = DeviceStateCache()
    private var states: [String: (WUSPDeviceState, DeviceData)] = [:]
    /// Remote-access reports of every device, from one `ListDeviceStates`.
    public private(set) var remoteReports: [String: RemoteAccessReport] = [:]
    public private(set) var remoteReportsLoaded = false

    public init() {}

    public func get(_ key: String) -> (WUSPDeviceState, DeviceData)? { states[key] }

    public func put(_ key: String, _ state: WUSPDeviceState, _ data: DeviceData) {
        states[key] = (state, data)
        remoteReports[key] = data.remote
    }

    public func setRemoteReports(_ reports: [String: RemoteAccessReport]) {
        remoteReports.merge(reports) { _, new in new }
        remoteReportsLoaded = true
    }

    public func clear() {
        states.removeAll()
        remoteReports.removeAll()
        remoteReportsLoaded = false
    }
}

/// One device page: its stored WUSP snapshot, read once when the page opens
/// and again only from Refresh (section 5.3). No timers.
@MainActor
@Observable
public final class DevicePageModel {
    public let publicKey: String
    public private(set) var state: WUSPDeviceState?
    public private(set) var data: DeviceData?
    public private(set) var loading = false
    public private(set) var syncing = false
    public private(set) var error: String?
    public private(set) var loadedAt: Date?
    /// Bumped whenever the shown snapshot changes (a read or an accepted
    /// write): views key expensive derived work on it.
    public private(set) var revision = 0
    public var selectedTab: DeviceTab = .overview
    /// Show the management tabs (settings, data model, backups, RouterOS).
    public var managementTabs = false
    public private(set) var writing: Set<String> = []
    public private(set) var writeError: String?
    public private(set) var writeNotice: String?
    @ObservationIgnored private var writeTail: Task<Void, Never>?
    @ObservationIgnored private var accessLoaded = false
    /// The supported data model (GetSupportedDM), once read: access flags
    /// and the Data model tab's objects.
    public private(set) var supportedDM: [WUSPSupportedDMEntry] = []
    public private(set) var loadingSupportedDM = false
    /// After a write the device didn't acknowledge, read the paths back after
    /// these delays and settle on the device's values (the web's
    /// confirmSetFromDevice). Bounded: three reads, then stop.
    @ObservationIgnored public var confirmDelays: [Duration] = [.seconds(3), .seconds(7), .seconds(12)]
    /// The control whose last write failed, so its row can show why.
    public private(set) var failedKey: String?

    @ObservationIgnored private let api: any DeviceAPI
    @ObservationIgnored private let cache: DeviceStateCache

    public init(publicKey: String, api: any DeviceAPI, cache: DeviceStateCache = .shared) {
        self.publicKey = publicKey
        self.api = api
        self.cache = cache
        if let (state, data) = cache.get(publicKey) {
            self.state = state
            self.data = data
        }
    }

    public func tabs(peer: Peer?) -> [DeviceTab] {
        let stale = peer.map { DeviceTabCatalog.isStale(peer: $0, lastSync: state?.lastSyncAt) } ?? false
        let hasWUSP = !stale && (data?.fieldCount ?? 0) > 0
        let routerOS = managementTabs && peer.map { DeviceTabCatalog.supportsRouterOSWorkspace($0, hasWUSP: hasWUSP) } ?? false
        return DeviceTabCatalog.tabs(data, stale: stale, management: managementTabs, routerOS: routerOS)
    }

    /// The API the page reads with (the management tabs write with it too).
    public var deviceAPI: any DeviceAPI { api }

    /// The stored snapshot as shown, with any accepted writes applied.
    public var snapshot: WUSPSnapshot { state?.snapshot ?? WUSPSnapshot() }

    public func isStale(peer: Peer?) -> Bool {
        peer.map { DeviceTabCatalog.isStale(peer: $0, lastSync: state?.lastSyncAt) } ?? false
    }

    /// The page opened: one `GetDeviceState`.
    public func load() async {
        guard !publicKey.isEmpty, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            try await read()
            error = nil
        } catch {
            self.error = Self.message(error)
        }
    }

    /// Refresh (⌘R): one `SyncDeviceState`, then `GetDeviceState`. The old
    /// data stays visible meanwhile.
    public func refresh() async {
        guard !publicKey.isEmpty, !syncing else { return }
        syncing = true
        defer { syncing = false }
        do {
            try await api.syncDeviceState(publicKey: publicKey)
            try await read()
            error = nil
        } catch {
            self.error = Self.message(error)
        }
    }

    private func read() async throws {
        var state = try await api.deviceState(publicKey: publicKey)
        // Keep the supported data model's access across re-reads (the web
        // merges it on every load), so write controls don't disappear.
        if !supportedDM.isEmpty, let s = state?.snapshot { state?.snapshot = s.mergingAccess(supportedDM) }
        let read = state
        // Large snapshots (OLTs) parse off the main actor.
        let data = await Task.detached(priority: .userInitiated) {
            read.map { DeviceData.from($0.snapshot) }
        }.value
        self.state = state
        self.data = data ?? DeviceData()
        loadedAt = Date()
        revision &+= 1
        if let state, let data { cache.put(publicKey, state, data) }
    }

    // MARK: Writes (the web's wuspStore.sendSet/sendOperate/sendAdd/sendDelete)

    public func isWriting(_ key: String) -> Bool { writing.contains(key) }

    public func clearWriteStatus() {
        writeError = nil
        writeNotice = nil
        failedKey = nil
    }

    /// Writes parameters. Accepted or pending writes show at once.
    @discardableResult
    public func set(_ params: [WUSPParam], key: String) async -> WUSPOutcome {
        await serial(key) {
            do {
                let outcome = try await self.api.wuspSet(peerID: self.publicKey, params: params)
                switch outcome {
                case .success, .pending:
                    await self.applyLocal { $0.upsert(params) }
                    self.writeNotice = outcome == .pending ? "pending" : "saved"
                    if outcome == .pending {
                        let check = Task { await self.confirmPending(params, key: key) }
                        self.confirmTask = check
                    }
                case .failed(let m):
                    self.writeError = m
                }
                return outcome
            } catch {
                self.writeError = Self.message(error)
                return .failed(self.writeError ?? "")
            }
        }
    }

    /// Runs a command (`Device.Reboot()`, a modem or OS-user operation).
    @discardableResult
    public func operate(_ command: String, inputs: [WUSPParam] = [], key: String) async -> WUSPOperateReply? {
        await serial(key) {
            do {
                let reply = try await self.api.wuspOperate(peerID: self.publicKey, command: command, inputs: inputs)
                switch reply.outcome {
                case .failed(let m): self.writeError = m
                case .pending: self.writeNotice = "pending"
                case .success:
                    self.writeNotice = "done"
                    let outputs = reply.outputs.filter { WUSPSnapshot.isValidPath($0.path) }
                    if !outputs.isEmpty { await self.applyLocal { $0.upsert(outputs) } }
                }
                return reply
            } catch {
                self.writeError = Self.message(error)
                return nil
            }
        }
    }

    /// Adds an object instance, then re-reads the device.
    @discardableResult
    public func add(objectPath: String, params: [WUSPParam], key: String) async -> Bool {
        let ok: Bool = await serial(key) {
            do {
                let reply = try await self.api.wuspAdd(peerID: self.publicKey, objectPath: objectPath, params: params)
                if case .failed(let m) = reply.outcome { self.writeError = m; return false }
                self.writeNotice = "added"
                return true
            } catch {
                self.writeError = Self.message(error)
                return false
            }
        }
        if ok { await refresh() }
        return ok
    }

    /// Deletes object instances, then re-reads the device.
    @discardableResult
    public func delete(paths: [String], key: String) async -> Bool {
        let ok: Bool = await serial(key) {
            do {
                let outcome = try await self.api.wuspDelete(peerID: self.publicKey, paths: paths)
                if case .failed(let m) = outcome { self.writeError = m; return false }
                await self.applyLocal { $0.remove(prefixes: paths) }
                self.writeNotice = "deleted"
                return true
            } catch {
                self.writeError = Self.message(error)
                return false
            }
        }
        if ok { await refresh() }
        return ok
    }

    /// Write controls need each path's access. Stored snapshots usually
    /// carry it; when this one carries none, read the supported data model
    /// once (the web's ensureCapabilities).
    public func loadAccessIfNeeded() async {
        guard !accessLoaded, let state, state.snapshot.access.isEmpty, !state.snapshot.isEmpty else { return }
        guard let entries = try? await api.wuspSupportedDM(peerID: publicKey), !entries.isEmpty else { return }
        // Only a successful read counts: a cancelled or failed one is retried
        // the next time a tab that needs it opens.
        accessLoaded = true
        supportedDM = entries
        await applyLocal { $0 = $0.mergingAccess(entries) }
    }

    /// The Data model tab's objects and not-reported values: one
    /// GetSupportedDM when the tab opens (or Refresh), as the web does.
    public func loadSupportedDM(force: Bool = false) async {
        guard !publicKey.isEmpty, !loadingSupportedDM, force || supportedDM.isEmpty, state != nil else { return }
        loadingSupportedDM = true
        defer { loadingSupportedDM = false }
        guard let entries = try? await api.wuspSupportedDM(peerID: publicKey), !entries.isEmpty else { return }
        accessLoaded = true
        supportedDM = entries
        await applyLocal { $0 = $0.mergingAccess(entries) }
    }

    /// The last read-back started for a pending write (tests await it).
    @ObservationIgnored public private(set) var confirmTask: Task<Void, Never>?

    /// The web's `comparableSetValue`: booleans and lists compare loosely.
    nonisolated static func comparable(_ value: String) -> String {
        let t = value.trimmingCharacters(in: .whitespaces)
        switch t.lowercased() {
        case "true", "1", "on", "yes", "enabled": return "true"
        case "false", "0", "off", "no", "disabled": return "false"
        default:
            return t.contains(",") ? t.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ",") : t
        }
    }

    /// Reads back the paths of a write the device didn't acknowledge, up to
    /// three times, and settles on what the device holds.
    func confirmPending(_ params: [WUSPParam], key: String) async {
        let paths = Array(Set(params.map(\.path))).sorted()
        var want: [String: String] = [:]
        for p in params { want[p.path] = Self.comparable(p.value) }
        var lastSeen: [WUSPParam] = []
        for delay in confirmDelays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            if Task.isCancelled { return }
            guard let reply = try? await api.wuspGet(peerID: publicKey, paths: paths), reply.0.succeeded else { continue }
            let got = reply.1
            lastSeen = got
            var have: [String: String] = [:]
            for p in got { have[p.path] = Self.comparable(p.value) }
            if want.allSatisfy({ have[$0.key] == $0.value }) {
                await applyLocal { $0.upsert(got) }
                if writeNotice == "pending" { writeNotice = "saved" }
                return
            }
        }
        if !lastSeen.isEmpty { await applyLocal { $0.upsert(lastSeen) } }
        if writeNotice == "pending" { writeNotice = nil }
        writeError = lastSeen.isEmpty ? "notConfirmed" : "notKept"
        failedKey = key
    }

    private func applyLocal(_ change: (inout WUSPSnapshot) -> Void) async {
        guard var next = state else { return }
        change(&next.snapshot)
        let snapshot = next.snapshot
        let data = await Task.detached(priority: .userInitiated) { DeviceData.from(snapshot) }.value
        state = next
        self.data = data
        revision &+= 1
        cache.put(publicKey, next, data)
    }

    /// One write at a time per device, as the web's enqueueWUSPMutation.
    private func serial<T: Sendable>(_ key: String, _ op: @escaping @MainActor () async -> T) async -> T {
        let previous = writeTail
        writing.insert(key)
        writeError = nil
        writeNotice = nil
        let task = Task { @MainActor in
            _ = await previous?.value
            return await op()
        }
        writeTail = Task { _ = await task.value }
        let result = await task.value
        writing.remove(key)
        failedKey = writeError == nil ? nil : key
        return result
    }

    nonisolated static func message(_ error: Error) -> String {
        switch error {
        case ConsoleError.refused(let text): return text
        case ConsoleError.timedOut: return "timeout"
        case ConsoleError.connectionLost, ConsoleError.notReady: return "offline"
        default: return error.localizedDescription
        }
    }
}
