import AppKit
import os
import WantasticConsole
import WantasticControl
import WantasticKit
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
    private var console: ConsoleWindowController?
    private let logger = Logger(subsystem: "app.wantastic.mac", category: "app")

    static func main() {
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
        if DataDeclaration.isAccepted() {
            start()
            return
        }
        let window = DataDeclarationWindow(mode: .firstUse) { [weak self] in
            guard let self else { return }
            self.declaration = nil
            self.start()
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
        tray.openConsoleWindow = { [weak self] in self?.showConsole() }
        tray.openAccountDeletion = { [weak self] in self?.showConsoleAccount() ?? false }
        self.controller = controller
        self.tray = tray
        signInIfNeeded(controller)
        tray.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        waiter?.cancel()
    }

    /// The Dock icon (shown while the console window is open) reopens it.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if console != nil, !flag { showConsole() }
        return true
    }

    /// "Open Wantastic…": the native console window, in the tray's language.
    private func showConsole() {
        guard DataDeclaration.isAccepted() else { return }
        if console == nil {
            let strings = ConsoleStrings(TrayStrings.current.language)
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
            console = ConsoleWindowController(strings: strings) { [weak self] in
                ConsoleSession(services: .live(appVersion: version), strings: strings, host: self)
            }
        }
        console?.show()
    }

    /// About › "Delete account…": the native console's Account page, where
    /// the account is deleted, when the console is signed in. Otherwise
    /// false, and the tray opens the web console's account page.
    private func showConsoleAccount() -> Bool {
        guard DataDeclaration.isAccepted(), ConsoleSession.hasStoredSession() else { return false }
        showConsole()
        console?.show(section: .account)
        return true
    }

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
