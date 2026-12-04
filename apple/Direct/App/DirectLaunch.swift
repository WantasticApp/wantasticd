import AppKit
import NetworkExtension
import os
import ServiceManagement
import WantasticDirectKit

/// What the direct flavour adds at launch (docs/macos-native-migration.md):
/// the self-updater, the system extension activation (every launch, which is
/// also how an update replaces the running extension), and, while the
/// wantasticd daemon still runs this Mac's tunnel, the migration window
/// before anything else.
@MainActor
final class DirectLaunch {
    static let shared = DirectLaunch()

    private let logger = Logger(subsystem: DirectFlavour.appBundleID, category: "launch")
    private let activator = SystemExtensionActivator()
    private let daemon = DaemonClient()
    private var window: MigrationWindowController?
    private var proceed: (() -> Void)?
    private var running = false
    /// Set once the launch decision is made: the app's normal start
    /// (`proceed`) re-enters applicationDidFinishLaunching, which must then
    /// go straight on.
    private var decided = false

    /// Starts the direct-only services and decides, asynchronously, whether
    /// the app is in migration mode. Returns true the first time: the caller
    /// waits, and `proceed` runs once the app may start normally (at once
    /// when no daemon owns the tunnel, after the move otherwise). Later
    /// calls return false.
    func launch(proceed: @escaping () -> Void) -> Bool {
        guard !decided else { return false }
        decided = true
        DirectUpdater.shared.start()
        self.proceed = proceed
        Task { await decide() }
        return true
    }

    /// The daemon shares this Mac's device key with the system extension
    /// (one key, one live tunnel): while it has not handed over, the app
    /// shows only the migration window. The state comes from the daemon's
    /// /api/status, since its state file is root-only. A daemon that does
    /// not answer is not taken as absent: the system extension (root) is
    /// asked whether one is installed. When neither can answer (no daemon
    /// API, extension not activated yet) the app starts normally, and the
    /// extension's own start guard (ExtensionStartGuard) refuses the tunnel
    /// while a daemon is installed: closed either way.
    private func decide() async {
        let state = await daemon.migrationState()
        var daemonOwnsTunnel = state.map { $0.state != .done && $0.state != .committed } ?? false
        var handedOver = state.map { $0.state == .done || $0.state == .committed } ?? false
        if state == nil, let ext = await extensionState() {
            daemonOwnsTunnel = ext.daemonInstalled != false && ext.daemonOwnsTunnel
            handedOver = ext.state == .done || ext.state == .committed
        }
        if CommandLine.arguments.contains("--migrate") || daemonOwnsTunnel {
            showMigration()
            return
        }
        activateInBackground()
        if handedOver {
            Task { await self.applyOnDemandAfterMove() }
        }
        continueStart()
    }

    /// The extension's migrate.state, bounded: nil when it does not answer.
    private func extensionState() async -> DaemonMigrationState? {
        let reply = await Task.detached {
            DirectTunnelClient.shared.requestSync(#"{"op":"migrate.state"}"#, timeout: 5)
        }.value
        return XPCRequestPolicy.parseMigrateState(reply)
    }

    /// On-demand after the move when the daemon was always-on (docs 2.4
    /// step 7.5), once (OnDemandPolicy). The state comes from the root
    /// extension: the daemon is gone by now.
    private func applyOnDemandAfterMove() async {
        let defaults = UserDefaults.standard
        let state = await DirectTunnelClient.shared.migrationState()
        guard OnDemandPolicy.shouldEnable(state, alreadyApplied: defaults.bool(forKey: OnDemandPolicy.appliedKey)) else {
            return
        }
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            guard let m = all.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == DirectFlavour.tunnelBundleID
            }) else { return }
            m.onDemandRules = [NEOnDemandRuleConnect()]
            m.isOnDemandEnabled = true
            try await m.saveToPreferences()
            defaults.set(true, forKey: OnDemandPolicy.appliedKey)
            defaults.set(true, forKey: OnDemandPolicy.keepOnDemandKey)
            logger.info("on-demand on: the daemon was always-on")
        } catch {
            logger.error("on-demand: \(String(describing: error), privacy: .public)")
        }
    }

    private func continueStart() {
        let next = proceed
        proceed = nil
        next?()
    }

    private func activateInBackground() {
        Task {
            do {
                _ = try await activator.activate()
            } catch {
                logger.error("system extension: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func showMigration() {
        let w = MigrationWindowController()
        w.model.run = { [weak self] in self?.runMigration() }
        w.model.later = { NSApp.terminate(nil) }
        // An approval given later in System Settings continues the move.
        activator.onActivated = { [weak self] in
            if self?.window?.model.phase == .needsApproval { self?.runMigration() }
        }
        window = w
        w.show()
    }

    private func runMigration() {
        guard !running, let window else { return }
        running = true
        window.model.phase = .working("Setting up the Wantastic network extension…")
        let steps = LiveMigrationSteps(activator: activator)
        Task {
            let outcome = await MigrationFlow(steps: steps).run()
            running = false
            switch outcome {
            case .needsApproval: window.model.phase = .needsApproval
            case .rebootRequired: window.model.phase = .rebootRequired
            case .failed(let why): window.model.phase = .failed(why)
            case .committed:
                window.model.phase = .working("Removing the old background service…")
                await waitForDone()
                finish()
            }
        }
    }

    /// The daemon's finish script writes "done" once it removed itself. The
    /// extension (root) reads the state file; a daemon that stopped
    /// answering has also gone.
    private func waitForDone() async {
        for _ in 0..<120 {
            if await DirectTunnelClient.shared.migrationState()?.state == .done { return }
            if await daemon.migrationState() == nil { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func finish() {
        window?.model.phase = .finished
        do {
            try SMAppService.mainApp.register()
        } catch {
            logger.error("login item: \(String(describing: error), privacy: .public)")
        }
        Task {
            await applyOnDemandAfterMove()
            try? await Task.sleep(for: .seconds(2))
            window?.close()
            window = nil
            continueStart()
        }
    }
}
