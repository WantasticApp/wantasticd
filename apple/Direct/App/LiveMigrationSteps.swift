import Foundation
import NetworkExtension
import WantasticDirectKit

/// The real steps of the handover (docs/macos-native-migration.md 2.4):
/// the system extension, its XPC check, the VPN configuration, the daemon's
/// endpoints and the tunnel.
final class LiveMigrationSteps: MigrationSteps, @unchecked Sendable {
    let activator: SystemExtensionActivator
    let daemon = DaemonClient()
    // Set by saveVPNConfiguration, read by the later steps; MigrationFlow
    // runs the steps one after another.
    private let lock = NSLock()
    private var _manager: NETunnelProviderManager?
    private var manager: NETunnelProviderManager? {
        get { lock.lock(); defer { lock.unlock() }; return _manager }
        set { lock.lock(); _manager = newValue; lock.unlock() }
    }

    init(activator: SystemExtensionActivator) {
        self.activator = activator
    }

    func activateExtension() async throws -> ActivationResult {
        try await activator.activate()
    }

    func checkState() async throws -> String {
        try await DirectTunnelClient.shared.migrateCheck()
    }

    func saveVPNConfiguration() async throws {
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        let m = all.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == DirectFlavour.tunnelBundleID
        } ?? NETunnelProviderManager()
        let proto = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = DirectFlavour.tunnelBundleID
        proto.serverAddress = "Wantastic"
        m.protocolConfiguration = proto
        m.localizedDescription = "Wantastic"
        m.isEnabled = true
        // On-demand stays off until the move is done (2.4 step 7.5).
        m.isOnDemandEnabled = false
        try await m.saveToPreferences()
        try await m.loadFromPreferences()
        manager = m
    }

    func daemon(_ op: DaemonOp, token: String) async throws {
        try await daemon.call(op, token: token)
    }

    func startTunnel() async throws {
        guard let manager else { throw DirectError("no VPN configuration") }
        // No start options: the core reads config.conf from the state
        // directory the daemon used.
        try manager.connection.startVPNTunnel()
    }

    func waitConnected() async throws {
        guard let manager else { throw DirectError("no VPN configuration") }
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            switch manager.connection.status {
            case .connected:
                // The hub handshake: the daemon's commit check pings the hub
                // through this tunnel; give it a moment to complete.
                try await Task.sleep(for: .seconds(3))
                return
            case .disconnected, .invalid:
                if Date().timeIntervalSince(deadline.addingTimeInterval(-90)) > 10 {
                    throw DirectError("the Wantastic tunnel did not start")
                }
            default:
                break
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw DirectError("the Wantastic tunnel did not connect in time")
    }

    func stopTunnel() async {
        manager?.connection.stopVPNTunnel()
    }
}
