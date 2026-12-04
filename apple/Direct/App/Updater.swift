import AppKit
import NetworkExtension
import os
import Sparkle
import WantasticDirectKit

/// The direct app's self-update: Sparkle 2 (docs/macos-native-migration.md
/// section 3). Only this flavour links Sparkle; the App Store app never
/// updates itself (App Review 2.4.5). The feed, its EdDSA key and the
/// automatic checks are in Info.plist (SUFeedURL, SUPublicEDKey,
/// SURequireSignedFeed, SUEnableInstallerLauncherService, ...).
@MainActor
final class DirectUpdater: NSObject, SPUUpdaterDelegate {
    static let shared = DirectUpdater()

    private let logger = Logger(subsystem: DirectFlavour.appBundleID, category: "update")
    private let policy = UpdateInstallPolicy()
    private var controller: SPUStandardUpdaterController?
    private var pendingInstall: (() -> Void)?
    private var downloadedAt: Date?
    private var critical = false
    private var timer: Timer?
    /// The direct tunnel's activity, from NEVPNStatusDidChange (the quiet
    /// moment for an install).
    private var activity = TunnelActivity()
    private var statusObserver: NSObjectProtocol?

    func start() {
        guard controller == nil else { return }
        // No key in this build (owner action A4 pending): no updater, no
        // error alerts. Release builds get it from SPARKLE_PUBLIC_ED_KEY.
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        guard !key.trimmingCharacters(in: .whitespaces).isEmpty else {
            logger.info("no Sparkle public key in this build; self-update off")
            return
        }
        // No Sparkle UI in normal use: checks and downloads run in the
        // background; the install waits for a quiet moment (below).
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        statusObserver = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Task { await DirectUpdater.shared.refreshActivity() } }
        }
        Task { await refreshActivity() }
    }

    /// Reads the direct VPN configuration's status into `activity`. Until it
    /// has been read, the tunnel counts as busy.
    func refreshActivity() async {
        guard let all = try? await NETunnelProviderManager.loadAllFromPreferences() else { return }
        let direct = all.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == DirectFlavour.tunnelBundleID
        }
        let up: Bool
        switch direct?.connection.status ?? .invalid {
        case .connected, .connecting, .reasserting, .disconnecting: up = true
        default: up = false
        }
        activity.update(connected: up, at: Date())
    }

    /// The tray's About › "Check for Updates…".
    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UpdateChannels.allowed()
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let install = UncheckedBlock(immediateInstallHandler)
        let isCritical = item.isCriticalUpdate
        MainActor.assumeIsolated {
            pendingInstall = install.call
            downloadedAt = Date()
            critical = isCritical
            scheduleInstallCheck()
        }
        return true
    }

    /// Every 5 minutes: install when the policy says the moment is quiet.
    /// The tunnel drops for a few seconds while the system extension is
    /// replaced (3.4).
    private func scheduleInstallCheck() {
        timer?.invalidate()
        checkInstall()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            MainActor.assumeIsolated { DirectUpdater.shared.checkInstall() }
        }
    }

    private func checkInstall() {
        guard let install = pendingInstall, let downloadedAt else { return }
        let now = Date()
        if policy.installNow(now: now, downloadedAt: downloadedAt, lastTraffic: activity.lastTraffic(now: now), critical: critical) {
            logger.info("installing the downloaded update")
            pendingInstall = nil
            timer?.invalidate()
            install()
        }
    }
}

private struct UncheckedBlock: @unchecked Sendable {
    let call: () -> Void
    init(_ call: @escaping () -> Void) { self.call = call }
}
