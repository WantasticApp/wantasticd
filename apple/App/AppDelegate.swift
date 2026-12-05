import AppKit
import NetworkExtension
import os
import WantasticConsole
import WantasticConsoleAPI
import WantasticControl
import WantasticDevicePages
import WantasticKit
import WantasticMacUI
import WantasticTerminal
import WantasticTray
import WantasticTunnel

/// The menu-bar app: the tray, the tunnel controller behind it and, on a Mac
/// that is not signed in yet, the claim flow. All of it waits for the data
/// declaration (guideline 5.4) to be accepted.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: TunnelController?
    private var tray: TrayMenu?
    private var waiter: ClaimWaiter?
    private var declaration: DataDeclarationWindow?
    /// The main window, device, terminal and Settings windows
    /// (MAC_MAIN_WINDOW.md section 2).
    private var hub: WindowHub?
    private let logger = Logger(subsystem: "app.wantastic.mac", category: "app")

    static func main() {
        // Arabic chosen for the app (WANTASTIC_LANG) on a system in another
        // language: AppKit must mirror too, or the split view and toolbar
        // stay left to right while the SwiftUI columns flip. The argument
        // domain lasts for this launch only and nothing is saved.
        if TrayStrings.current.language == "ar", Locale.preferredLanguages.first?.hasPrefix("ar") != true {
            var args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            args["AppleLanguages"] = ["ar"]
            // AppKit's own switch for a right-to-left interface.
            args["NSForceRightToLeftWritingDirection"] = true
            args["AppleTextDirection"] = true
            UserDefaults.standard.setVolatileDomain(args, forName: UserDefaults.argumentDomain)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    /// Until the data declaration is accepted the app shows only its
    /// window: no menu-bar item (whose Connect would add the VPN
    /// configuration), no claim key, login QR code or network request.
    /// Closing the window quits.
    func applicationDidFinishLaunching(_ notification: Notification) {
        #if WANTASTIC_DIRECT
        // The direct (Developer ID) flavour: self-update, the system
        // extension and, when the daemon installed this app, the move from
        // the daemon first (Direct/App/DirectLaunch.swift).
        if DirectLaunch.shared.launch(proceed: { [weak self] in self?.applicationDidFinishLaunching(notification) }) {
            return
        }
        #endif
        #if DEBUG
        if MacFixture.isOn {
            startFixtures()
            return
        }
        #endif
        let launchedAsLoginItem = Self.launchedAsLoginItem()
        if DataDeclaration.isAccepted() {
            start()
            // A user launch (Finder, Dock, Spotlight) opens the window; a
            // login-item launch stays in the menu bar (section 2.3, M9).
            if !launchedAsLoginItem && UserDefaults.standard.object(forKey: "main.showOnLaunch") as? Bool ?? true {
                showMain()
            }
            return
        }
        let window = DataDeclarationWindow(mode: .firstUse) { [weak self] in
            guard let self else { return }
            self.declaration = nil
            self.start()
            // First run: the main window opens after Continue.
            self.showMain()
        }
        declaration = window
        window.show()
    }

    /// The tray and, when not signed in, the sign-in. Loading the tunnel
    /// configuration does not create it: the system asks to add it on the
    /// first Connect or the first start after sign-in.
    private func start() {
        let stateDir = try? TunnelConfiguration.stateDirectory()
        // A sign-in's configuration rides on the start only until the core
        // has saved one; after that it would undo an account switch.
        let controller = TunnelController(needsStartConfig: {
            stateDir.map { !Self.isSignedIn(stateDir: $0) } ?? true
        })
        let tray = TrayMenu(controller: controller)
        tray.openConsoleWindow = { [weak self] in self?.showMain() }
        tray.openAccountDeletion = { [weak self] in self?.showConsoleAccount() ?? false }
        tray.quickActions = { [weak self] entry in self?.trayQuickActions(entry) ?? [] }
        tray.activeAccountName = { [weak self] in self?.hub?.model.activeAccountName }
        self.controller = controller
        self.tray = tray
        signInIfNeeded(controller)
        tray.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        waiter?.cancel()
        RDPFile.removeAll()
    }

    /// Opened again while running (Finder double-click, Dock click,
    /// `open -a Wantastic`): always the main window (section 2.3).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain()
        return true
    }

    /// Closing the last window keeps the menu-bar app running.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Deep links: wantastic://home, peers/<public key>, devices/<id>[/<tab>],
    /// ssh/<id> (the device's Tools tab: never connects by itself), settings.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first, url.scheme == "wantastic", let hub = windowHub() else { return }
        let parts = [url.host ?? ""] + url.pathComponents.filter { $0 != "/" }
        switch parts.first {
        case "peers":
            hub.showMain()
            if parts.count > 1 { hub.model.openPeer(parts[1]) } else { hub.show(.peers) }
        case "devices", "ssh":
            hub.showMain()
            if parts.count > 1 {
                hub.model.pendingDeviceTab = parts.first == "ssh" ? .tools
                    : (parts.count > 2 ? DeviceTab(rawValue: parts[2]) : nil)
                hub.model.openDevice(parts[1])
            } else {
                hub.show(.devices)
            }
        case "settings": hub.showSettings()
        default: hub.show(.home)
        }
    }

    /// The launch Apple event says whether a login item started the app.
    private static func launchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication,
              let value = event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue else { return false }
        return value == keyAELaunchedAsLogInItem
    }

    // MARK: Windows

    /// The window hub, made on first use (never before the declaration).
    private func windowHub() -> WindowHub? {
        if let hub { return hub }
        guard let controller, DataDeclaration.isAccepted() || MacFixtureSwitch.isOn else { return nil }
        let language = TrayStrings.current.language
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let strings = ConsoleStrings(language)
        var makeConsole: @MainActor () -> ConsoleSession = { [weak self] in
            ConsoleSession(services: .live(appVersion: version), strings: strings, host: self)
        }
        var makeAPI: @MainActor (ConsoleSession) -> any DeviceAPI = { LiveDeviceAPI(connection: $0.services.connection, downloads: $0.snapshotDownloads) }
        var terminal = TerminalServices.live(appGroup: "group.app.wantastic.mac")
        #if DEBUG
        if MacFixture.isOn {
            makeConsole = { [weak self] in
                let session = ConsoleSession(services: MacFixture.consoleServices(), strings: strings, host: self)
                session.signInForUITests(tenantID: "fixture-tenant", email: "alex@example.com")
                return session
            }
            makeAPI = { _ in MacFixtureDeviceAPI() }
            terminal = .memory()
        }
        #endif
        let model = MainWindowModel(controller: controller, language: language, terminal: terminal,
                                    makeConsole: makeConsole, makeDeviceAPI: makeAPI)
        var settingsHooks = SettingsHooks()
        settingsHooks.resetVPN = { [weak self] in await self?.resetVPNConfiguration() }
        settingsHooks.deleteAccount = { [weak self] in
            self?.hub?.show(.account)
        }
        settingsHooks.firewallStealth = { FirewallStealth.isOn() == true }
        settingsHooks.coreVersion = { Self.coreVersion() }
        let hub = WindowHub(model: model, settingsHooks: settingsHooks)
        model.hooks.showDeclaration = { [weak self] in self?.showDeclarationReview() }
        hub.showDeclaration = { [weak self] in self?.showDeclarationReview() }
        hub.onQuit = { [weak self] in self?.quitCompletely() }
        #if DEBUG
        if MacFixture.isOn { MacFixture.applyNavigation(model) }
        #endif
        self.hub = hub
        return hub
    }

    /// A device's quick actions in the tray: the remote-access kinds it
    /// reports (dimmed with the reason when this Mac cannot reach it), its
    /// device page, and the peer in the main window.
    private func trayQuickActions(_ entry: PeerMenuEntry) -> [TrayQuickAction] {
        guard let hub = windowHub() else { return [] }
        let model = hub.model
        let d = model.deviceStrings
        let device = model.consoleDevice(publicKey: entry.publicKey)
        let name = device?.displayName ?? entry.name
        let access = model.directAccess(publicKey: entry.publicKey, name: name, address: entry.vpnIP, online: true)
        var actions = model.endpoints(publicKey: entry.publicKey).map { e in
            TrayQuickAction(title: d.remoteTitle(e.kind), symbol: e.kind.symbol, enabled: access == .ok,
                            help: d.reason(access) ?? d.remoteTo(e.kind, device: name)) {
                model.openRemote(e.kind, name: name, publicKey: entry.publicKey, address: entry.vpnIP, port: e.port,
                                 nla: e.requiresNLA)
            }
        }
        if let device {
            actions.append(TrayQuickAction(title: model.mac("peers.openDevice"), symbol: "macwindow") {
                hub.showMain()
                model.openDevice(device.id)
            })
        }
        actions.append(TrayQuickAction(title: model.mac("tray.showPeer"), symbol: "point.3.connected.trianglepath.dotted") {
            hub.showMain()
            model.openPeer(entry.publicKey)
        })
        return actions
    }

    /// "Open Wantastic" (tray, Dock, reopen): the main window.
    private func showMain() {
        windowHub()?.showMain()
    }

    /// About › "Delete account…": the window's Account page, where the
    /// account is deleted, when the console is signed in. Otherwise false,
    /// and the tray opens the web console's account page.
    private func showConsoleAccount() -> Bool {
        guard DataDeclaration.isAccepted(), ConsoleSession.hasStoredSession(), let hub = windowHub() else { return false }
        hub.show(.account)
        return true
    }

    private func showDeclarationReview() {
        let window = DataDeclarationWindow(mode: .review) { [weak self] in self?.declaration = nil }
        declaration = window
        window.show()
    }

    /// Quit from the window's ⌘Q: as the tray's Quit, the VPN stops first.
    private func quitCompletely() {
        guard let controller else {
            NSApp.terminate(nil)
            return
        }
        controller.stopPolling()
        Task {
            await controller.disconnectAndWait()
            NSApp.terminate(nil)
        }
    }

    /// Settings › Diagnostics › "Reset VPN configuration".
    private func resetVPNConfiguration() async {
        guard let controller else { return }
        await controller.disconnectAndWait()
        #if !WANTASTIC_DIRECT
        if let managers = try? await NETunnelProviderManager.loadAllFromPreferences() {
            for manager in managers { try? await manager.removeFromPreferences() }
        }
        #endif
        await controller.load()
    }

    /// The core's version (the `version` op answers without a session).
    nonisolated static func coreVersion() -> String {
        #if WANTASTIC_DIRECT
        return "—"
        #else
        guard let reply = GoCoreEngine.shared.request(#"{"op":"version"}"#),
              let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]
        else { return "—" }
        return object["version"] as? String ?? "—"
        #endif
    }

    #if DEBUG
    /// UI fixtures: a fake tunnel and console; nothing real is touched.
    private func startFixtures() {
        guard let fixture = UITestFixture.current else { return }
        if let appearance = MacFixture.forcedAppearance { NSApp.appearance = appearance }
        let controller = TunnelController(loader: fixture.loader, needsStartConfig: { false })
        self.controller = controller
        Task {
            await controller.load()
            controller.startPolling()
            self.showMain()
            self.openFixtureTerminal()
        }
    }

    /// `-UITestTerminal host:port:user`: a terminal window to a test SSH
    /// server, signing in with the key in the app container's
    /// tmp/wantastic-uitest-ssh-key (memory store only); `-UITestTrust`
    /// answers the host-key question.
    private func openFixtureTerminal() {
        guard let spec = MacFixture.argument("-UITestTerminal"), let hub = windowHub() else { return }
        let parts = spec.split(separator: ":").map(String.init)
        guard parts.count == 3, let port = Int(parts[1]) else { return }
        let keyFile = FileManager.default.temporaryDirectory.appendingPathComponent("wantastic-uitest-ssh-key")
        if let text = try? String(contentsOf: keyFile, encoding: .utf8) {
            try? SSHKeyManager.importKey(text, into: hub.model.terminal.secrets)
        }
        hub.openTerminal(SSHTarget(deviceID: "uitest-\(parts[0])", deviceName: "build-server", address: parts[0], port: port,
                                   user: parts[2]),
                         credentials: SSHCredentials(useKey: true))
        if ProcessInfo.processInfo.arguments.contains("-UITestTrust") {
            Task {
                for _ in 0..<50 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if let session = hub.keyTerminal, case .awaitingHostKey = session.state {
                        session.answerHostKey(trust: true)
                        break
                    }
                }
            }
        }
    }
    #endif

    /// With no account configuration in the App Group container, does what
    /// the daemon does on a desktop that is not signed in: keeps a claim key,
    /// shows its link in the tray ("Scan to log in" and "Log in in
    /// browser…", which opens the console's approval page) and waits for the
    /// console to approve it. Once approved, the tunnel starts with the new
    /// account's configuration, which the core then keeps.
    private func signInIfNeeded(_ controller: TunnelController) {
        let stateDir: URL
        do {
            stateDir = try TunnelConfiguration.stateDirectory()
        } catch {
            logger.error("no App Group container: \(String(describing: error), privacy: .public)")
            return
        }
        if Self.isSignedIn(stateDir: stateDir) { return }
        let key: ClaimKey
        do {
            key = try SignIn.loadOrCreateKey(stateDir: stateDir)
        } catch {
            logger.error("claim key: \(error.localizedDescription, privacy: .public)")
            return
        }
        logger.info("not signed in; waiting for the claim of \(key.publicKey, privacy: .public)")
        controller.claim = key.claimStatus

        // claim.wait blocks its thread for up to a minute at a time, so the
        // wait runs on a thread of its own. The app links the Go core only
        // for these two sessionless ops; the tunnel's core runs in the
        // extension.
        #if WANTASTIC_DIRECT
        // The claim runs in the system extension, against its device ID
        // (docs/macos-native-migration.md 1.4).
        let waiter = ClaimWaiter(key: key, stateDir: stateDir.path, request: { DirectTunnelClient.shared.requestSync($0) })
        #else
        let waiter = ClaimWaiter(key: key, stateDir: stateDir.path, request: { GoCoreEngine.shared.request($0) })
        #endif
        self.waiter = waiter
        let logger = self.logger
        let thread = Thread { [weak self] in
            let config = waiter.run { why in logger.error("claim wait: \(why, privacy: .public)") }
            guard let config else { return }
            Task { @MainActor in await self?.signedIn(config) }
        }
        thread.name = "app.wantastic.mac.claim"
        thread.start()
    }

    /// Whether the tunnel's core has an account configuration. The direct
    /// flavour's system extension keeps it where the app cannot read, so
    /// it is asked over XPC; when it cannot answer, the app does not start
    /// a claim of its own.
    nonisolated private static func isSignedIn(stateDir: URL) -> Bool {
        #if WANTASTIC_DIRECT
        return DirectTunnelClient.shared.hasConfig() ?? true
        #else
        return SignIn.isSignedIn(stateDir: stateDir)
        #endif
    }

    private func signedIn(_ config: String) async {
        guard let controller else { return }
        waiter = nil
        logger.info("claimed; starting the tunnel")
        controller.claim = nil
        do {
            try await controller.connect(config: config)
        } catch {
            // The tray shows the tunnel down; its Connect starts it with the
            // same configuration.
            logger.error("first start: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - The console window's view of this Mac

extension AppDelegate: ConsoleHost {
    /// This Mac's device key while its tunnel is signed in to an account.
    var thisMacPublicKey: String? {
        guard let stateDir = try? TunnelConfiguration.stateDirectory(), Self.isSignedIn(stateDir: stateDir) else {
            return nil
        }
        if let key = controller?.status?.pubKey, !key.isEmpty { return key }
        // The tunnel is down: the device key is the claim key it signed in with.
        let file = stateDir.appendingPathComponent(SignIn.keyFileName)
        guard let data = try? Data(contentsOf: file), let key = try? JSONDecoder().decode(ClaimKey.self, from: data) else {
            return nil
        }
        return key.publicKey.isEmpty ? nil : key.publicKey
    }

    /// The console account this Mac belonged to was deleted: its device key
    /// is revoked on every hub, so the tunnel can never work again.
    /// Disconnect, remove the account configuration and the revoked key, and
    /// return the tray to "Log in" (a new claim key is made).
    func tunnelAccountDeleted() async {
        guard let controller else { return }
        logger.info("console account deleted; signing this Mac's tunnel out")
        await controller.disconnectAndWait()
        if let stateDir = try? TunnelConfiguration.stateDirectory() {
            for name in [SignIn.configFileName, SignIn.keyFileName] {
                try? FileManager.default.removeItem(at: stateDir.appendingPathComponent(name))
            }
        }
        signInIfNeeded(controller)
    }

    /// Console pages carry the app-session marker (I-D4): no purchase UI.
    func open(_ url: URL) {
        NSWorkspace.shared.open(ConsoleLink.marked(url))
    }
}
