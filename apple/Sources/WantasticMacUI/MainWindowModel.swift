#if os(macOS)
import AppKit
import Foundation
import Observation
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticControl
import WantasticDevicePages
import WantasticKit
import WantasticTerminal
import WantasticTray

/// The sidebar's items (MAC_MAIN_WINDOW.md section 3.3). Every item is a
/// native page; there is no Billing page (owner decision 2026-12-05: the
/// Account page shows the plan with one button to the web billing page).
public enum SidebarItem: String, CaseIterable, Identifiable, Hashable, Sendable {
    case home, peers, devices, overview, account
    case topology, exitNodes, localAccess, access

    public var id: String { rawValue }

    public var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .peers: return "point.3.connected.trianglepath.dotted"
        case .devices: return "laptopcomputer.and.iphone"
        case .overview: return "gauge.with.dots.needle.33percent"
        case .account: return "person.crop.circle"
        case .topology: return "point.3.filled.connected.trianglepath.dotted"
        case .exitNodes: return "arrow.up.forward.circle"
        case .localAccess: return "house"
        case .access: return "checkmark.shield"
        }
    }

    public var tint: WTTint {
        switch self {
        case .home, .overview: return .exit
        case .peers: return .direct
        case .devices: return .devices
        case .account: return .relay
        case .topology, .access: return .devices
        case .exitNodes: return .exit
        case .localAccess: return .direct
        }
    }

    public var titleKey: String { "sidebar." + rawValue }

    /// ⌘1…⌘9.
    public static let numbered: [SidebarItem] = [.home, .peers, .devices, .overview, .account, .topology, .exitNodes,
                                                 .localAccess, .access]

    /// Pages that need the console account.
    public var needsConsole: Bool {
        switch self {
        case .devices, .overview, .account, .topology, .access: return true
        default: return false
        }
    }
}

/// What the app gives the window: its windows, sheets and lifecycle hooks.
@MainActor
public struct MainWindowHooks {
    public var openTerminal: (SSHTarget, SSHCredentials?) -> Void = { _, _ in }
    public var openDeviceWindow: (String) -> Void = { _ in }
    public var openSettings: (SettingsTab) -> Void = { _ in }
    /// Widens the main window to at least this content width (the sidebar
    /// was shown in a window too narrow for it).
    public var ensureMainWidth: (CGFloat) -> Void = { _ in }
    public var showDeclaration: () -> Void = {}
    public var addAccountLink: (URL) -> Void = { NSWorkspace.shared.open($0) }
    public var tunnelAccountDeleted: () async -> Void = {}

    public init() {}
}

/// The main window's state and actions: the iOS `AppModel`'s Home and Peers
/// logic (`WantasticAppModel`), driven by the tray's tunnel controller, plus
/// the console session the window opens.
@MainActor
@Observable
public final class MainWindowModel {
    public let controller: TunnelController
    public let strings: IOSStrings
    public let consoleStrings: ConsoleStrings
    public let deviceStrings: DeviceStrings
    public let mac: MacStrings
    public var hooks = MainWindowHooks()
    public let terminal: TerminalServices

    // Navigation
    public var selection: SidebarItem? = .home {
        didSet {
            if persistsSelection, let selection { UserDefaults.standard.set(selection.rawValue, forKey: "main.selection") }
        }
    }
    public var search = ""
    public var peersFilter: PeerFilter = .all
    public var selectedPeerKey: String?
    /// The main window's content width, from AppKit (the SwiftUI root can
    /// report its own minimum instead when the window is narrower).
    public var mainWindowWidth: CGFloat = 0
    public var selectedDeviceID: String?
    /// A device asked for (deep link, tray, search) before the list has it.
    public var requestedDeviceID: String?
    public var inspectorShown = true
    /// A device tab to show when the next device page opens (deep links, fixtures).
    public var pendingDeviceTab: DeviceTab?
    /// Remember the sidebar selection across launches (off in UI fixtures).
    @ObservationIgnored public var persistsSelection = true
    public var showExitSheet = false

    // Home and Peers actions (iOS AppModel)
    public private(set) var action: TunnelAction = .none
    public private(set) var exitTarget: (name: String, ip: String)?
    public private(set) var offerPending = false
    public private(set) var localPending = false
    public private(set) var gatewayLatency = GatewayLatency()
    @ObservationIgnored private var gatewayLatencyAt: Date?
    public private(set) var pingResults: [String: PingResult] = [:]
    public private(set) var pinging: Set<String> = []
    public var errorMessage: String?
    public private(set) var canRetry = false
    @ObservationIgnored private var retry: (() async -> Void)?
    public var consoleCardDismissed = false

    // Console
    public private(set) var console: ConsoleSession?
    public private(set) var devices: DevicesStore?
    public private(set) var homeDevices: DeviceCounts?
    @ObservationIgnored private var homeDevicesAt: Date?
    public private(set) var remoteReports: [String: RemoteAccessReport] = [:]
    @ObservationIgnored private let makeConsole: @MainActor () -> ConsoleSession
    @ObservationIgnored private let makeDeviceAPI: @MainActor (ConsoleSession) -> any DeviceAPI
    @ObservationIgnored public private(set) var deviceAPI: (any DeviceAPI)?
    /// The signed-in console account (the switcher's real name, Account).
    public private(set) var consoleAccount: AccountInfo?
    /// This Mac is one of the console account's devices.
    public private(set) var thisMacInConsole = false
    /// Fixtures answer the console pages themselves.
    @ObservationIgnored public var pagesAPIOverride: (any ConsolePagesAPI)?
    /// One ping run per device page and per peer (by public key).
    @ObservationIgnored private var pingRuns: [String: PingRun] = [:]
    public let checkCache = RemoteCheckCache()
    public let launcher: RemoteLauncher
    @ObservationIgnored private var devicesTask: Task<Void, Never>?
    @ObservationIgnored private var lastTunnelUp = false

    public init(controller: TunnelController, language: String, terminal: TerminalServices,
                makeConsole: @escaping @MainActor () -> ConsoleSession,
                makeDeviceAPI: @escaping @MainActor (ConsoleSession) -> any DeviceAPI) {
        self.controller = controller
        self.terminal = terminal
        strings = IOSStrings(language, device: "Mac")
        consoleStrings = ConsoleStrings(language)
        deviceStrings = DeviceStrings(language)
        mac = MacStrings(language)
        launcher = RemoteLauncher(strings: DeviceStrings(language))
        self.makeConsole = makeConsole
        self.makeDeviceAPI = makeDeviceAPI
        if let raw = UserDefaults.standard.string(forKey: "main.selection"), let item = SidebarItem(rawValue: raw) {
            selection = item
        }
    }

    public var isRightToLeft: Bool { strings.isRightToLeft }

    // MARK: Console session

    /// The console session, opened on first use (the window's appearance).
    @discardableResult
    public func consoleSession() -> ConsoleSession {
        if let console { return console }
        let session = makeConsole()
        console = session
        deviceAPI = makeDeviceAPI(session)
        devices = DevicesStore(session: session)
        return session
    }

    public var consoleSignedIn: Bool { console?.phase == .signedIn }

    /// The console pages' calls (Account security, Topology, Access control).
    public var pagesAPI: (any ConsolePagesAPI)? {
        if let pagesAPIOverride { return pagesAPIOverride }
        guard let api = deviceAPI else { return nil }
        return LiveConsolePagesAPI { service, method, json in
            try await api.rpc(service, method, json: json, timeout: .seconds(20))
        }
    }

    /// The account name and whether this Mac belongs to it (once per sign-in
    /// and on refresh; both are cached reads).
    public func refreshConsoleAccount() async {
        guard let console, console.phase == .signedIn else {
            consoleAccount = nil
            thisMacInConsole = false
            return
        }
        if let account = try? await console.api.account() { consoleAccount = account }
        thisMacInConsole = await console.isThisMacInAccount()
    }

    /// The ping run of a device page or a peer, kept while the window lives.
    func devicePing(_ key: String) -> PingRun {
        if let run = pingRuns[key] { return run }
        let run = PingRun()
        pingRuns[key] = run
        return run
    }

    /// Starts the console and the live device list (once).
    public func startConsole() async {
        let session = consoleSession()
        await session.start()
        if devicesTask == nil, let devices {
            devicesTask = Task { await devices.run() }
        }
        await refreshHomeDevices(force: true)
        await refreshConsoleAccount()
    }

    /// The window closed: the console connection ends with it.
    public func teardown() async {
        devicesTask?.cancel()
        devicesTask = nil
        if let console { await console.teardown() }
        console = nil
        devices = nil
        deviceAPI = nil
        consoleAccount = nil
        pingRuns = [:]
        DeviceStateCache.shared.clear()
    }

    /// Home's Devices tile: at most once a minute unless forced.
    public func refreshHomeDevices(force: Bool = false) async {
        guard let console, console.phase == .signedIn else {
            homeDevices = nil
            return
        }
        if !force, let at = homeDevicesAt, Date().timeIntervalSince(at) < 60 { return }
        homeDevicesAt = Date()
        if let summary = try? await console.api.dashboardSummary() {
            homeDevices = DeviceCounts(online: summary.peersOnline, total: summary.peersTotal)
        }
    }

    /// The Devices list's remote-access buttons: one `ListDeviceStates`
    /// when the list first opens and on ⌘R; only the remote-access paths are
    /// kept (section 4.3). Refused under a tag-limited share: then rows get
    /// buttons once each device is opened.
    public func loadRemoteReports(force: Bool = false) async {
        guard let deviceAPI, consoleSignedIn else { return }
        if !force, DeviceStateCache.shared.remoteReportsLoaded {
            remoteReports = DeviceStateCache.shared.remoteReports
            return
        }
        guard let states = try? await deviceAPI.listDeviceStates() else { return }
        let reports = await Task.detached(priority: .utility) {
            var out: [String: RemoteAccessReport] = [:]
            for state in states {
                let sub = state.snapshot.subtree(RemoteAccessReport.prefix)
                if let report = RemoteAccessReport.from(sub) { out[state.peerID] = report }
            }
            return out
        }.value
        DeviceStateCache.shared.setRemoteReports(reports)
        remoteReports = DeviceStateCache.shared.remoteReports
    }

    /// A device page read its snapshot: its report joins the rows.
    public func noteReport(_ report: RemoteAccessReport?, publicKey: String) {
        remoteReports[WireGuardKey.canonical(publicKey)] = report
    }

    // MARK: Peers ⇔ devices (section 4.4)

    public var peers: [PeerInfo] { controller.status?.peers ?? [] }

    public func tunnelPeer(publicKey: String) -> PeerInfo? {
        guard !publicKey.isEmpty else { return nil }
        // The core lists keys in hex, the console in base64.
        return peers.first { WireGuardKey.same($0.publicKey, publicKey) }
    }

    public func consoleDevice(publicKey: String) -> Peer? {
        guard consoleSignedIn, !publicKey.isEmpty else { return nil }
        return devices?.peers.value?.first { WireGuardKey.same($0.publicKey, publicKey) }
    }

    public func consoleDevice(id: String) -> Peer? {
        devices?.peers.value?.first { $0.id == id }
    }

    /// Section 8.5 for one device.
    public func directAccess(publicKey: String, name: String, address: String, online: Bool) -> DirectAccess {
        DirectAccess.evaluate(tunnelUp: controller.tunnelStatus.isUp,
                              account: accountMatch(publicKey: publicKey, address: address),
                              deviceOnline: online, deviceName: name, hasAddress: !address.isEmpty,
                              vpnAccountName: activeAccountName)
    }

    /// Whether a device is in this Mac's VPN account (AccountIdentity): the
    /// tunnel's peers, the console's own list of this account's devices, the
    /// tenant IDs, then the overlay subnet. Unknown never blocks.
    public func accountMatch(publicKey: String, address: String) -> AccountMatch {
        AccountIdentity.match(devicePublicKey: publicKey, deviceAddress: address,
                              tunnelPeerKeys: peers.map(\.publicKey),
                              thisMacInConsoleAccount: consoleSignedIn && thisMacInConsole,
                              vpnTenant: controller.accounts.first(where: \.active)?.name,
                              consoleTenantID: consoleSignedIn ? consoleAccount?.tenantId : nil,
                              thisMacAddresses: controller.status?.ips ?? [])
    }

    /// The "couldn't confirm the account" note for a tool that may run.
    public func accountWarning(publicKey: String, name: String, address: String, online: Bool) -> String? {
        let access = directAccess(publicKey: publicKey, name: name, address: address, online: online)
        return deviceStrings.warning(access, account: accountMatch(publicKey: publicKey, address: address))
    }

    /// The remote-access endpoints known for a device (agent report, else a
    /// cached one-shot check).
    public func endpoints(publicKey: String) -> [RemoteEndpoint] {
        RemoteAccessResolver.endpoints(report: remoteReports[WireGuardKey.canonical(publicKey)],
                                       check: checkCache.result(for: publicKey),
                                       scannedPorts: consoleDevice(publicKey: publicKey)?.discoveredPorts.map(\.port) ?? [])
    }

    /// The one-shot check (section 8.4): only from an opened device or
    /// peer, only without the agent's report, only when reachable.
    public func runCheck(publicKey: String, address: String, access: DirectAccess) async {
        guard RemoteAccessResolver.mayCheck(report: remoteReports[WireGuardKey.canonical(publicKey)], access: access) else { return }
        let result = await ReachabilityCheck.run(host: LaunchTargets.bareAddress(address))
        checkCache.store(result, for: publicKey)
        checkVersion += 1
    }

    /// Bumped when a check finishes, so views re-read the cache.
    public private(set) var checkVersion = 0

    public func checkVersionBump() { checkVersion += 1 }

    /// Tunnel state changes: a reconnect makes checks stale.
    public func tunnelStateChanged() {
        let up = controller.tunnelStatus.isUp
        if up && !lastTunnelUp { checkCache.tunnelReconnected() }
        lastTunnelUp = up
    }

    // MARK: Home (iOS AppModel)

    public var home: HomeViewState {
        HomeViewState.derive(status: controller.status, latency: gatewayLatency, tunnelStatus: controller.tunnelStatus,
                             action: action, exitTarget: exitTarget, offerPending: offerPending,
                             localPending: localPending, hasVPNConfiguration: controller.tunnelStatus != .invalid,
                             strings: strings)
    }

    public var exitPicker: ExitPickerState {
        ExitPickerState.derive(status: controller.status, latency: pingResults, pendingIP: exitTarget?.ip,
                               tunnelRunning: controller.tunnelStatus.isUp, strings: strings)
    }

    public var tiles: HomeTiles {
        HomeTiles.derive(status: controller.status, tunnelRunning: controller.tunnelStatus.isUp,
                         consoleSignedIn: console?.phase != .signedOut, devices: homeDevices, strings: strings)
    }

    public var attention: HomeAttention? {
        let up = controller.tunnelStatus.isUp
        let exitDown = HomeAttention.exitDown(status: controller.status, picker: exitPicker, pings: pingResults,
                                              tunnelRunning: up)
        return HomeAttention.pick(showsAllowBanner: home.showsAllowBanner,
                                  configurationInvalid: controller.tunnelStatus == .invalid,
                                  errorMessage: errorMessage, canRetry: canRetry, trayState: home.hero.state,
                                  exitDown: exitDown, consoleSignedOut: console?.phase == .signedOut,
                                  consoleCardDismissed: consoleCardDismissed)
    }

    /// The active account's name: the core's, unless that is only the
    /// default "Account N" and the console knows the real one.
    public var activeAccountName: String? {
        let core = controller.accounts.first(where: \.active)?.name
        let resolved = AccountDisplayName.resolve(coreName: core, console: consoleSignedIn ? consoleAccount : nil,
                                                  thisMacInConsoleAccount: thisMacInConsole)
        if let resolved, !resolved.isEmpty { return resolved }
        // Never the raw account ID: the switcher says "Account" instead.
        return nil
    }

    /// A core account's name for menus (the active one may take the console's).
    public func accountTitle(_ account: Account) -> String {
        if account.active, let name = activeAccountName { return name }
        let name = account.name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty || AccountDisplayName.isGenerated(name) ? mac("toolbar.account") : name
    }

    public var isSignedIn: Bool { controller.status?.claim == nil }

    public func toggleTunnel() async {
        if controller.tunnelStatus.isUp || controller.tunnelStatus == .connecting {
            await disconnect()
        } else {
            await connect()
        }
    }

    public func connect() async {
        errorMessage = nil
        action = .connecting
        defer { action = .none }
        do {
            _ = try await controller.connect()
        } catch {
            failed(error.localizedDescription) { [weak self] in await self?.connect() }
        }
    }

    public func disconnect() async {
        action = .disconnecting
        defer { action = .none }
        await controller.disconnectAndWait()
        gatewayLatency = GatewayLatency()
    }

    public func useExit(ip: String, name: String) async {
        exitTarget = (name, ip)
        defer { exitTarget = nil }
        await perform({ _ = try await self.controller.jumpTo(ip: ip) }) { [weak self] in
            await self?.useExit(ip: ip, name: name)
        }
    }

    public func stopUsingExit() async {
        await perform({ _ = try await self.controller.comeBack() }) { [weak self] in await self?.stopUsingExit() }
    }

    public func setExitOffer(_ on: Bool) async {
        offerPending = true
        defer { offerPending = false }
        await perform({ _ = try await self.controller.setExitOffer(on) }) { [weak self] in await self?.setExitOffer(on) }
    }

    public func setLocalAccess(_ on: Bool) async {
        localPending = true
        defer { localPending = false }
        await perform({ _ = try await self.controller.setLocalAccess(on) }) { [weak self] in
            await self?.setLocalAccess(on)
        }
    }

    public func retryLastFailed() async {
        guard let retry else { return }
        errorMessage = nil
        await retry()
    }

    private func failed(_ message: String, retry: (() async -> Void)?) {
        errorMessage = message
        self.retry = retry
        canRetry = retry != nil
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void,
                         retry: (() async -> Void)? = nil) async {
        errorMessage = nil
        do {
            try await work()
        } catch {
            failed(error.localizedDescription, retry: retry)
        }
        await controller.refresh()
    }

    /// One round trip to the gateway (Home's latency, while Home shows).
    public func probeGateway() async {
        guard controller.tunnelStatus.isUp, let gateway = controller.status?.gateway, !gateway.isEmpty else { return }
        let reply = try? await controller.ping(ip: gateway, count: 1, timeoutMs: 1000)
        gatewayLatency = GatewayProbe.update(gatewayLatency, lastAt: gatewayLatencyAt, reply: reply)
        gatewayLatencyAt = Date()
    }

    /// Pings one peer (count 1 from a row, 4 from the inspector) or all.
    public func ping(ip: String?, count: Int) async {
        let key = ip ?? "*"
        guard !pinging.contains(key) else { return }
        pinging.insert(key)
        defer { pinging.remove(key) }
        do {
            let reply = try await controller.ping(ip: ip, count: count, intervalMs: count > 1 ? 200 : nil, timeoutMs: 1000)
            if !reply.error.isEmpty { failed(reply.error, retry: nil) }
            for r in reply.results { pingResults[r.ip] = r }
        } catch {
            failed(error.localizedDescription, retry: nil)
        }
    }

    // MARK: Accounts

    public func refreshAccounts() async {
        guard controller.tunnelStatus.isUp else { return }
        _ = try? await controller.listAccounts()
    }

    public func useAccount(_ id: String) async {
        await perform({ _ = try await self.controller.useAccount(id: id) })
    }

    public func addAccount() async {
        errorMessage = nil
        do {
            let reply = try await controller.addAccount()
            if !reply.error.isEmpty { failed(reply.error, retry: nil) }
            if let link = reply.added?.claimURL, !link.isEmpty, let url = URL(string: ConsoleLink.marked(link, force: true)) {
                hooks.addAccountLink(url)
            }
        } catch {
            failed(error.localizedDescription, retry: nil)
        }
    }

    public func removeAccount(_ id: String) async {
        await perform({ _ = try await self.controller.removeAccount(id: id) })
    }

    public func renameAccount(_ id: String, to name: String) async {
        await perform({ _ = try await self.controller.renameAccount(id: id, name: name) })
    }

    // MARK: Navigation

    public func showPeers(filter: PeerFilter) {
        peersFilter = filter
        search = ""
        selection = .peers
    }

    public func openPeer(_ publicKey: String) {
        search = ""
        selection = .peers
        selectedPeerKey = publicKey
        inspectorShown = true
    }

    public func openDevice(_ id: String) {
        search = ""
        selection = .devices
        selectedDeviceID = id
        requestedDeviceID = id
    }


    public func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(IOSStrings.plain(text), forType: .string)
    }

    // MARK: Diagnostics

    public func diagnostics(appVersion: String, build: String) async -> String {
        var report = DiagnosticsReport(appVersion: appVersion, build: build,
                                       osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                                       model: Self.machine(), vpnStatus: String(describing: controller.tunnelStatus),
                                       lastError: controller.loadError ?? "")
        if controller.tunnelStatus.isUp {
            if let memory = try? await controller.hostMemory(), memory.ok {
                report.memory = (memory.physFootprint, memory.available)
            }
            if let core = try? await controller.diagnostics() {
                report.core = core
                report.coreSource = "core diagnostics"
            }
        }
        return report.text
    }

    static func machine() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }
}
#endif
