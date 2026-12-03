import AppKit
import os
import WantasticControl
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
            stateDir.map { !SignIn.isSignedIn(stateDir: $0) } ?? true
        })
        let tray = TrayMenu(controller: controller)
        self.controller = controller
        self.tray = tray
        signInIfNeeded(controller)
        tray.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        waiter?.cancel()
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
        if SignIn.isSignedIn(stateDir: stateDir) { return }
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
        let waiter = ClaimWaiter(key: key, stateDir: stateDir.path, request: { GoCoreEngine.shared.request($0) })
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
