import Foundation

/// The app's side of the handover (docs/macos-native-migration.md 2.4 step
/// 3 onwards), as a sequence over injected steps so the order and the
/// failure handling are tested without the system frameworks. The daemon
/// holds the lease and verifies the commit independently; the app's job is
/// to never start its tunnel before `release` and to stop it and `abort`
/// on any failure after it.
public enum ActivationResult: Equatable, Sendable {
    case activated
    /// System Settings approval is pending (admin needed).
    case needsApproval
    /// The system finishes after a restart: the daemon stays live.
    case willCompleteAfterReboot
}

public protocol MigrationSteps: Sendable {
    func activateExtension() async throws -> ActivationResult
    /// migrate.check over XPC: the system extension validated the daemon's
    /// state directory and returns the handover token.
    func checkState() async throws -> String
    /// Adds the VPN configuration (on-demand off); the user must allow it.
    func saveVPNConfiguration() async throws
    func daemon(_ op: DaemonOp, token: String) async throws
    func startTunnel() async throws
    /// Until the native tunnel reports the hub handshake.
    func waitConnected() async throws
    func stopTunnel() async
}

public enum MigrationOutcome: Equatable, Sendable {
    /// The daemon committed; it now removes itself (state done follows).
    case committed
    case needsApproval
    case rebootRequired
    /// Nothing changed for the user: the daemon still runs the tunnel.
    case failed(String)
}

public struct MigrationFlow: Sendable {
    let steps: any MigrationSteps

    public init(steps: any MigrationSteps) { self.steps = steps }

    public func run() async -> MigrationOutcome {
        let token: String
        do {
            switch try await steps.activateExtension() {
            case .activated: break
            case .needsApproval: return .needsApproval
            case .willCompleteAfterReboot: return .rebootRequired
            }
            token = try await steps.checkState()
            try await steps.saveVPNConfiguration()
            try await steps.daemon(.ready, token: token)
            try await steps.daemon(.release, token: token)
        } catch {
            return .failed(String(describing: error))
        }
        // Released: from here on a failure stops the native tunnel and hands
        // the device back (the daemon's lease would do it after 180 s).
        do {
            try await steps.startTunnel()
            try await steps.waitConnected()
            try await steps.daemon(.commit, token: token)
            return .committed
        } catch {
            await steps.stopTunnel()
            try? await steps.daemon(.abort, token: token)
            return .failed(String(describing: error))
        }
    }
}
