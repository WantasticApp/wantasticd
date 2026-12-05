import Foundation
import NetworkExtension
import Observation
import os
import UIKit
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticControl
import WantasticDevicePages
import WantasticKit
import WantasticTerminal
import WantasticTray
import WantasticTunnel

/// The app's state: the iOS twin of the Mac's AppDelegate, in the same
/// order (declaration → sign-in → VPN configuration → tunnel), so the two
/// read side by side. Owns the tunnel controller, the claim wait, the
/// console session and the Home/Peers actions.
///
/// Until the data declaration is accepted nothing exists: no claim key, no
/// VPN configuration load, no network request, no console session
/// (guideline 5.4, ios/APP_PLAN.md section 3.1).
@Observable
@MainActor
final class AppModel {
    enum Tab: Hashable {
        case home, peers, console, settings
    }

    let strings: IOSStrings
    let consoleStrings: ConsoleStrings
    private(set) var declarationAccepted: Bool
    private(set) var controller: TunnelController
    var selectedTab: Tab = .home {
        didSet { updatePolling() }
    }

    // Sign-in (claim)
    private(set) var stateDir: URL?
    private(set) var claimKey: ClaimKey?
    private(set) var signInError: String?
    private(set) var waitingForApproval = false
    /// The claimed account configuration, kept until the first start saves it.
    private(set) var pendingConfig: String?
    private(set) var permissionDenied = false
    private(set) var configured = false

    // Home and Peers actions
    private(set) var action: TunnelAction = .none
    private(set) var exitTarget: (name: String, ip: String)?
    private(set) var offerPending = false
    private(set) var localPending = false
    private(set) var gatewayLatency = GatewayLatency()
    private var gatewayLatencyAt: Date?
    private(set) var pingResults: [String: PingResult] = [:]
    private(set) var pinging: Set<String> = []
    var errorMessage: String? {
        didSet { if errorMessage == nil { lastFailed = nil } }
    }
    /// The op behind `errorMessage`, when Home's card can run it again.
    private(set) var lastFailed: RetryOp?
    /// The Peers tab's filter (Home's tiles preset it).
    var peersFilter: PeerFilter = .all
    /// The Peers tab's pushed peer (public keys), e.g. from Home's search.
    var peersPath: [String] = []
    /// Home's Devices tile: the console's counts, loaded at most once a minute.
    private(set) var homeDevices: DeviceCounts?
    /// Console device ids by public key ("Open in Console" on a peer).
    private(set) var consoleDeviceIDs: [String: String] = [:]
    @ObservationIgnored private var homeDevicesAt: Date?
    /// The haptic to play next (MainTabs plays it with `.sensoryFeedback`).
    private(set) var haptic = HapticPulse()

    // Console
    private(set) var console: ConsoleSession?

    @ObservationIgnored private var waiter: ClaimWaiter?
    @ObservationIgnored private let webAuth = WebAuth()
    @ObservationIgnored private var handoff = HandoffFlow()
    @ObservationIgnored private var scenePhaseActive = true
    @ObservationIgnored private let logger = Logger(subsystem: AppIdentity.appBundleID, category: "app")
    #if DEBUG
    /// UI tests (`-UITestFixtures`): a fake tunnel and console, no system state.
    @ObservationIgnored let fixture = UITestFixture.current
    #endif

    // Device pages (MAC_MAIN_WINDOW.md section 9; Devices/DevicePagesHost.swift)
    let deviceTools = DeviceToolsState()
    /// Made on the first SSH connection (Devices/DevicePagesHost.swift).
    @ObservationIgnored var terminalStoresCache: TerminalStores?

    init() {
        let language = TrayStrings.current.language
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        strings = IOSStrings(language, device: isPad ? "iPad" : "iPhone")
        consoleStrings = ConsoleStrings(language, device: isPad ? .ipad : .iphone)
        declarationAccepted = DataDeclaration.isAccepted()
        let dir = try? TunnelConfiguration.stateDirectory()
        stateDir = dir
        controller = Self.makeController(stateDir: dir)
        #if DEBUG
        if let fixture {
            declarationAccepted = !fixture.onboarding
            stateDir = fixture.stateDir
            controller = TunnelController(loader: fixture.loader, needsStartConfig: { false })
            // The Allow card shows over the tabs (as after a declined prompt).
            if fixture.noVPNConfig { permissionDenied = true }
            // The one-shot remote-access check never leaves the app.
            deviceTools.probe = DevicePagesFixtures.probe
        }
        #endif
    }

    /// Plays `haptic` (once per call).
    func play(_ haptic: Haptic) {
        self.haptic = self.haptic.next(haptic)
    }

    private static func makeController(stateDir: URL?) -> TunnelController {
        // A sign-in's configuration rides on the start only until the core
        // has saved one; after that it would undo an account switch.
        TunnelController(needsStartConfig: {
            stateDir.map { !SignIn.isSignedIn(stateDir: $0) } ?? true
        })
    }

    // MARK: First run

    var onboarding: OnboardingStep {
        OnboardingStep.next(declarationAccepted: declarationAccepted, signedIn: isSignedIn,
                            hasVPNConfiguration: configured, permissionDenied: permissionDenied)
    }

    var isSignedIn: Bool {
        pendingConfig != nil || (stateDir.map { SignIn.isSignedIn(stateDir: $0) } ?? false)
    }

    /// Continue on the declaration: record it, then start everything else.
    func acceptDeclaration() {
        #if DEBUG
        // UI tests: the simulator's own acceptance is left as it was.
        if fixture != nil {
            declarationAccepted = true
            Task { await start() }
            return
        }
        #endif
        DataDeclaration.recordAcceptance()
        declarationAccepted = true
        Task { await start() }
    }

    /// After the declaration: load (never create) the VPN configuration.
    func start() async {
        guard declarationAccepted else { return }
        // Made (not opened) here, so the Console tab never creates state
        // while SwiftUI draws; it opens on the tab's first appearance.
        _ = consoleSession()
        await controller.load()
        configured = controller.tunnelStatus != .invalid
        updatePolling()
        #if DEBUG
        if let fixture, fixture.startError, lastFailed == nil {
            failed("The VPN could not start.", retry: .connect)
        }
        // -UITestDevice <id>: the Console tab with that device's page open.
        let args = ProcessInfo.processInfo.arguments
        if fixture != nil, let i = args.firstIndex(of: "-UITestDevice"), i + 1 < args.count {
            openConsoleDevice(args[i + 1])
        }
        #endif
    }

    /// The sign-in screen appeared: keep a claim key and wait for the
    /// console to approve it (as AppDelegate.signInIfNeeded).
    func prepareSignIn() {
        guard declarationAccepted, !isSignedIn, waiter == nil else { return }
        #if DEBUG
        if let fixture, fixture.noStorage {
            signInError = strings("signin.noStorage")
            return
        }
        #endif
        guard let stateDir else {
            signInError = strings("signin.noStorage")
            return
        }
        let key: ClaimKey
        do {
            // On iOS gethostname says nothing; the model ("iPhone") pre-fills
            // the console's name field and the user names the device there.
            key = try SignIn.loadOrCreateKey(stateDir: stateDir, hostname: UIDevice.current.model)
        } catch {
            signInError = strings("signin.keyError", ["error": error.localizedDescription])
            return
        }
        signInError = nil
        claimKey = key
        controller.claim = key.claimStatus
        #if DEBUG
        // UI tests: no claim wait (it would reach the network).
        if fixture != nil { return }
        #endif
        logger.info("not signed in; waiting for the claim of \(key.publicKey, privacy: .public)")
        startWaiter(key: key, stateDir: stateDir)
    }

    private func startWaiter(key: ClaimKey, stateDir: URL) {
        // claim.wait blocks its thread for up to a minute at a time. The app
        // links the Go core only for these sessionless ops.
        let waiter = ClaimWaiter(key: key, stateDir: stateDir.path, request: { GoCoreEngine.shared.request($0) })
        self.waiter = waiter
        let logger = self.logger
        let thread = Thread { [weak self] in
            let config = waiter.run { why in logger.error("claim wait: \(why, privacy: .public)") }
            guard let config else { return }
            Task { @MainActor in self?.claimed(config) }
        }
        thread.name = AppIdentity.appBundleID + ".claim"
        thread.start()
    }

    /// The claim link as opened from this app (the app-session marker and the
    /// one-sign-in request); `sheet` says where it opens.
    private func openableClaimLink(sheet: Bool) -> URL? {
        guard let key = claimKey else { return nil }
        return handoff.begin(sheet: sheet).claimURL(key.claimURL)
    }

    /// The plain claim link (copy, QR): marked, without the hand-off.
    var claimLinkForSharing: String? {
        claimKey.map { ConsoleLink.marked($0.claimURL, force: true) }
    }

    /// "Sign in with your browser".
    func openSignInSheet() {
        guard let url = openableClaimLink(sheet: true) else { return }
        waitingForApproval = true
        let started = webAuth.start(url) { [weak self] callback in
            self?.handoffReceived(callback, fromSheet: true)
        }
        if !started {
            handoff.sheetClosed()
            UIApplication.shared.open(url)
        }
    }

    /// `wantastic://claimed` reached the app outside the sheet.
    func handoffReturned(_ url: URL) {
        handoffReceived(url, fromSheet: false)
    }

    private func handoffReceived(_ callback: URL?, fromSheet: Bool) {
        switch handoff.received(callback, fromSheet: fromSheet) {
        case .exchange(let code, let pending):
            Task { await exchangeHandoff(code: code, handoff: pending) }
        case .fallback:
            // Closed before approval, or a portal without the hand-off: the
            // claim wait goes on; the Console tab signs in by itself.
            break
        }
    }

    /// I-D2: the claim approval's one-time code becomes the console session.
    /// Any failure leaves the console's own sign-in.
    private func exchangeHandoff(code: String, handoff: ConsoleHandoff) async {
        guard let key = claimKey else { return }
        let session = consoleSession()
        do {
            let stored = try await session.services.http.exchangeAppHandoff(code: code, verifier: handoff.verifier,
                                                                         devicePublicKey: key.publicKey)
            await session.adopt(stored)
            logger.info("console signed in through the claim hand-off")
        } catch {
            logger.info("hand-off not available: \(String(describing: error), privacy: .public)")
        }
    }

    /// Safari gets the hand-off request too (its return reaches the app as a
    /// `wantastic://claimed` link); copy and QR do not, since another device
    /// approves those.
    func openClaimInSafari() {
        guard let url = openableClaimLink(sheet: false) else { return }
        UIApplication.shared.open(url)
    }

    private func claimed(_ config: String) {
        waiter = nil
        waitingForApproval = false
        closeSheetAfterClaim()
        controller.claim = nil
        pendingConfig = config
        logger.info("claimed")
        if configured {
            Task { await connectFirst() }
        }
    }

    /// The claim is done; the portal's redirect with the hand-off code comes
    /// after the approval, so a sheet waiting for it stays open briefly. A
    /// sheet the user or another flow replaced in the meantime is left alone.
    private func closeSheetAfterClaim() {
        switch handoff.claimed() {
        case .none:
            break
        case .now:
            webAuth.cancel()
            handoff.sheetClosed()
        case .afterGrace:
            let generation = webAuth.generation
            Task { [weak self] in
                try? await Task.sleep(for: HandoffFlow.grace)
                guard let self, self.webAuth.isActive(generation) else { return }
                self.webAuth.cancel()
                self.handoff.sheetClosed()
            }
        }
    }

    /// The VPN explainer's Continue: adds the configuration (the system
    /// alert) and starts the tunnel with the claimed account.
    func connectFirst() async {
        action = .connecting
        defer { action = .none }
        do {
            try await controller.connect(config: pendingConfig)
            pendingConfig = nil
            permissionDenied = false
        } catch {
            logger.error("first start: \(error.localizedDescription, privacy: .public)")
            permissionDenied = controller.tunnelStatus == .invalid
            if !permissionDenied {
                failed(strings("home.error", ["error": error.localizedDescription]), retry: nil, context: .tunnel)
            }
            play(.error)
        }
        configured = controller.tunnelStatus != .invalid
    }

    // MARK: Retry

    /// An op Home's error card can run again.
    enum RetryOp: Equatable {
        case connect
        case useExit(ip: String, name: String)
        case stopExit
        case offer(Bool)
        case local(Bool)
    }

    /// Home's "Try again".
    func retryLastFailed() async {
        guard let op = lastFailed else { return }
        errorMessage = nil
        switch op {
        case .connect: await connect()
        case .useExit(let ip, let name): await useExit(ip: ip, name: name)
        case .stopExit: await stopUsingExit()
        case .offer(let on): await setExitOffer(on)
        case .local(let on): await setLocalAccess(on)
        }
    }

    /// Where an error came from, so each screen shows only its own (Home's
    /// card shows any).
    enum ErrorContext: Equatable {
        case tunnel, exit, accounts, ping
    }

    private(set) var errorContext: ErrorContext = .tunnel

    /// The Peers tab's error: the tunnel's and pings', not an account or
    /// exit-node op's (those show under Settings › Accounts and in the exit
    /// sheet; Home's card shows any).
    var peersErrorMessage: String? {
        guard let errorMessage, errorContext == .tunnel || errorContext == .ping else { return nil }
        return errorMessage
    }

    private func failed(_ message: String, retry: RetryOp?, context: ErrorContext = .tunnel) {
        errorContext = context
        errorMessage = message
        lastFailed = retry
    }

    // MARK: Navigation

    /// A Home tile or "Show all peers": the Peers tab with `filter`.
    func showPeers(filter: PeerFilter) {
        peersFilter = filter
        peersPath = []
        selectedTab = .peers
    }

    /// Search or Home's peer rows: the Peers tab with that peer open.
    func openPeer(_ publicKey: String) {
        selectedTab = .peers
        peersPath = [publicKey]
    }

    /// The Console tab at `section` (or its sign-in when signed out).
    func openConsole(_ section: ConsoleSection? = nil) {
        let session = consoleSession()
        if let section, session.phase == .signedIn { session.requestedSection = section }
        selectedTab = .console
    }

    /// The Console tab with one device open.
    func openConsoleDevice(_ id: String) {
        consoleSession().requestedDevice = id
        selectedTab = .console
    }

    /// The console device id of a tunnel peer, when it is in the signed-in account.
    func consoleDeviceID(publicKey: String) -> String? {
        guard console?.phase == .signedIn else { return nil }
        return consoleDeviceIDs[WireGuardKey.canonical(publicKey)]
    }

    /// Home's Devices tile: the console's counts, when it is signed in; at
    /// most once every 60 s unless `force` (pull to refresh).
    func refreshHomeDevices(force: Bool = false) async {
        guard let console, console.phase == .signedIn else {
            homeDevices = nil
            return
        }
        if !force, let at = homeDevicesAt, Date().timeIntervalSince(at) < 60 { return }
        homeDevicesAt = Date()
        if let summary = try? await console.api.dashboardSummary() {
            homeDevices = DeviceCounts(online: summary.peersOnline, total: summary.peersTotal)
        }
        if let peers = try? await console.api.peers() {
            // Keyed by the base64 spelling: the core's peer list uses hex.
            consoleDeviceIDs = Dictionary(peers.map { (WireGuardKey.canonical($0.publicKey), $0.id) },
                                          uniquingKeysWith: { a, _ in a })
        }
    }

    /// The active account's name, when the core has listed the accounts.
    var activeAccountName: String? {
        // Never the raw ID or the hub's generated "tenant-…" name.
        controller.accounts.first(where: \.active).flatMap {
            AccountDisplayName.resolve(coreName: $0.name, console: nil, thisMacInConsoleAccount: false)
        }
    }

    // MARK: Tunnel

    var home: HomeViewState {
        HomeViewState.derive(status: controller.status, latency: gatewayLatency, tunnelStatus: controller.tunnelStatus,
                             action: action, exitTarget: exitTarget, offerPending: offerPending,
                             localPending: localPending, hasVPNConfiguration: configured, strings: strings)
    }

    var exitPicker: ExitPickerState {
        ExitPickerState.derive(status: controller.status, latency: pingResults, pendingIP: exitTarget?.ip,
                               tunnelRunning: controller.tunnelStatus.isUp, strings: strings)
    }

    func toggleTunnel() async {
        switch home.hero.action {
        case .connect: await connect()
        case .disconnect: await disconnect()
        case .signIn: selectedTab = .home
        }
    }

    func connect() async {
        // A new attempt: an older error card is out of date.
        errorMessage = nil
        action = .connecting
        defer { action = .none }
        do {
            try await controller.connect(config: pendingConfig)
            pendingConfig = nil
        } catch {
            // Home's card carries its own title ("Something went wrong").
            failed(error.localizedDescription, retry: .connect)
            play(.error)
        }
        configured = controller.tunnelStatus != .invalid
    }

    func disconnect() async {
        action = .disconnecting
        defer { action = .none }
        await controller.disconnectAndWait()
        gatewayLatency = GatewayLatency()
    }

    func useExit(ip: String, name: String) async {
        exitTarget = (name, ip)
        defer { exitTarget = nil }
        if await perform({ _ = try await self.controller.jumpTo(ip: ip) }, retry: .useExit(ip: ip, name: name), context: .exit) {
            play(.lightImpact)
        }
    }

    func stopUsingExit() async {
        if await perform({ _ = try await self.controller.comeBack() }, retry: .stopExit, context: .exit) { play(.lightImpact) }
    }

    func setExitOffer(_ on: Bool) async {
        offerPending = true
        defer { offerPending = false }
        let ok = await perform({ _ = try await self.controller.setExitOffer(on) }, haptic: false, retry: .offer(on))
        play(Haptics.toggle(requested: on, now: controller.status?.exitNodeState?.offering, failed: !ok))
    }

    func setLocalAccess(_ on: Bool) async {
        localPending = true
        defer { localPending = false }
        let ok = await perform({ _ = try await self.controller.setLocalAccess(on) }, haptic: false, retry: .local(on))
        play(Haptics.toggle(requested: on, now: controller.status?.localAccess, failed: !ok))
    }

    /// Runs an op, then refreshes the status; false (with the error shown
    /// and, unless `haptic` is false, the error haptic) when it failed.
    @discardableResult
    private func perform(_ work: @escaping @MainActor () async throws -> Void, haptic: Bool = true,
                         retry: RetryOp? = nil, context: ErrorContext = .tunnel) async -> Bool {
        var ok = true
        errorMessage = nil
        do {
            try await work()
        } catch {
            failed(error.localizedDescription, retry: retry, context: context)
            ok = false
            if haptic { play(.error) }
        }
        await controller.refresh()
        return ok
    }

    /// One round trip to the gateway (Home's latency, every 5 s while Home
    /// shows a connected tunnel).
    func probeGateway() async {
        guard controller.tunnelStatus.isUp, let gateway = controller.status?.gateway, !gateway.isEmpty else { return }
        let reply = try? await controller.ping(ip: gateway, count: 1, timeoutMs: 1000)
        gatewayLatency = GatewayProbe.update(gatewayLatency, lastAt: gatewayLatencyAt, reply: reply)
        gatewayLatencyAt = Date()
    }

    /// Pings one peer (count 1 from a row, 4 from the detail) or all.
    func ping(ip: String?, count: Int, userStarted: Bool = false) async {
        let key = ip ?? "*"
        guard !pinging.contains(key) else { return }
        pinging.insert(key)
        defer { pinging.remove(key) }
        do {
            let reply = try await controller.ping(ip: ip, count: count, intervalMs: count > 1 ? 200 : nil, timeoutMs: 1000)
            if !reply.error.isEmpty { failed(reply.error, retry: nil, context: .ping) }
            for r in reply.results { pingResults[r.ip] = r }
            // Only "Ping all" (a wait the user started) ends with a haptic.
            if ip == nil, userStarted { play(Haptics.pingAll(reply)) }
        } catch {
            failed(error.localizedDescription, retry: nil, context: .ping)
            if ip == nil, userStarted { play(.error) }
        }
    }

    // MARK: Polling

    func scenePhaseChanged(active: Bool) {
        scenePhaseActive = active
        updatePolling()
        if active, declarationAccepted { Task { await controller.refresh() } }
    }

    /// Status is polled only while the app is in front and Home, Peers or
    /// Settings shows; Peers polls faster. NEVPNStatusDidChange keeps the
    /// state current otherwise.
    private func updatePolling() {
        guard declarationAccepted, scenePhaseActive, selectedTab != .console else {
            controller.stopPolling()
            return
        }
        controller.isMenuOpen = selectedTab == .peers
        controller.startPolling()
    }

    // MARK: Accounts

    func refreshAccounts() async {
        guard controller.tunnelStatus.isUp else { return }
        _ = try? await controller.listAccounts()
    }

    func addAccount() async {
        errorMessage = nil
        do {
            let reply = try await controller.addAccount()
            if !reply.error.isEmpty { failed(reply.error, retry: nil, context: .accounts) }
            if let link = reply.added?.claimURL, !link.isEmpty, let url = URL(string: ConsoleLink.marked(link, force: true)) {
                _ = webAuth.start(url) { _ in }
            }
        } catch {
            failed(error.localizedDescription, retry: nil, context: .accounts)
        }
    }

    func useAccount(_ id: String) async {
        await perform({ _ = try await self.controller.useAccount(id: id) }, context: .accounts)
    }

    func removeAccount(_ id: String) async {
        await perform({ _ = try await self.controller.removeAccount(id: id) }, context: .accounts)
    }

    func renameAccount(_ id: String, to name: String) async {
        await perform({ _ = try await self.controller.renameAccount(id: id, name: name) }, context: .accounts)
    }

    // MARK: Settings

    /// Diagnostics: the core's reply (and the extension's memory) with the
    /// tunnel up, else the tail of the core's log in the App Group.
    func diagnostics() async -> String {
        let info = Bundle.main.infoDictionary
        var report = DiagnosticsReport(
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "",
            build: info?["CFBundleVersion"] as? String ?? "",
            osVersion: UIDevice.current.systemVersion,
            model: Self.machine(),
            vpnStatus: String(describing: controller.tunnelStatus),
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
        if report.core.isEmpty, let stateDir,
           let log = try? String(contentsOf: stateDir.appendingPathComponent("wantastic-core.log"), encoding: .utf8) {
            report.core = DiagnosticsReport.tail(log)
            report.coreSource = "wantastic-core.log (last \(DiagnosticsReport.logTailLines) lines)"
        }
        return report.text
    }

    /// The extension's memory for Settings › About (nil while it is down).
    func extensionMemory() async -> HostMemory? {
        guard controller.tunnelStatus.isUp else { return nil }
        return try? await controller.hostMemory()
    }

    /// "Reset VPN configuration": disconnect, remove it, start over.
    func resetVPNConfiguration() async {
        await controller.disconnectAndWait()
        controller.stopPolling()
        #if DEBUG
        if let fixture {
            controller = TunnelController(loader: fixture.loader, needsStartConfig: { false })
            await start()
            return
        }
        #endif
        if let managers = try? await NETunnelProviderManager.loadAllFromPreferences() {
            for manager in managers { try? await manager.removeFromPreferences() }
        }
        controller = Self.makeController(stateDir: stateDir)
        configured = false
        await start()
    }

    /// The core's version (the `version` op answers without a session).
    nonisolated static func coreVersion() -> String {
        guard let reply = GoCoreEngine.shared.request(#"{"op":"version"}"#),
              let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]
        else { return "—" }
        return object["version"] as? String ?? "—"
    }

    /// "iPhone17,1".
    static func machine() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    // MARK: Console

    /// The console session, made on first use (never before the declaration).
    func consoleSession() -> ConsoleSession {
        if let console { return console }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        #if DEBUG
        if let fixture {
            let session = ConsoleSession(services: fixture.consoleServices(), strings: consoleStrings, host: self)
            if !fixture.consoleSignedOut {
                session.signInForUITests(tenantID: fixture.tenantID, email: fixture.email)
            }
            console = session
            return session
        }
        #endif
        let session = ConsoleSession(services: .live(appVersion: version), strings: consoleStrings, host: self)
        console = session
        return session
    }

    /// Settings › Delete account: the Console tab's Account page.
    func showAccountDeletion() {
        let session = consoleSession()
        session.requestedSection = .account
        selectedTab = .console
    }

    func open(_ url: URL) {
        UIApplication.shared.open(ConsoleLink.marked(url))
    }

    /// The device's public key (the core's, else the claim key it signed in with).
    var devicePublicKey: String? {
        guard let stateDir, SignIn.isSignedIn(stateDir: stateDir) else { return nil }
        if let key = controller.status?.pubKey, !key.isEmpty { return key }
        let file = stateDir.appendingPathComponent(SignIn.keyFileName)
        guard let data = try? Data(contentsOf: file), let key = try? JSONDecoder().decode(ClaimKey.self, from: data),
              !key.publicKey.isEmpty
        else { return nil }
        return key.publicKey
    }
}

// MARK: - The console's view of this device

extension AppModel: ConsoleHost {
    var thisMacPublicKey: String? { devicePublicKey }

    /// The console account this device belonged to was deleted: its key is
    /// revoked, so disconnect, remove the account configuration and the key
    /// (decision D7), and go back to sign-in.
    func tunnelAccountDeleted() async {
        logger.info("console account deleted; signing this device's tunnel out")
        await controller.disconnectAndWait()
        if let stateDir {
            for name in [SignIn.configFileName, SignIn.keyFileName] {
                try? FileManager.default.removeItem(at: stateDir.appendingPathComponent(name))
            }
        }
        claimKey = nil
        pendingConfig = nil
        selectedTab = .home
    }
}
