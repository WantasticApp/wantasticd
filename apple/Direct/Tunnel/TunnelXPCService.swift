import Foundation
import os
import WantasticDirectKit
import WantasticTunnel

/// The system extension's Mach service (NEMachServiceName). The name is in
/// the global namespace, so every connection must come from our direct app:
/// the listener puts a code-signing requirement on each peer (team
/// 7R6PNABZ7H, identifier app.wantastic.mac.direct), and the system refuses
/// the messages of any other process.
final class TunnelXPCListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener = NSXPCListener(machServiceName: DirectFlavour.machServiceName)
    private let stateDirectory: URL

    init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        super.init()
    }

    func start() {
        listener.delegate = self
        listener.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(DirectFlavour.appPeerRequirement)
        connection.exportedInterface = NSXPCInterface(with: WantasticTunnelXPC.self)
        connection.exportedObject = TunnelXPCService(stateDirectory: stateDirectory)
        connection.resume()
        return true
    }
}

/// Answers the app's requests with the extension's own core, under
/// XPCRequestPolicy (the allowed ops; the state directory forced to the
/// extension's).
final class TunnelXPCService: NSObject, WantasticTunnelXPC, @unchecked Sendable {
    private let stateDirectory: URL
    private let logger = Logger(subsystem: DirectFlavour.tunnelBundleID, category: "xpc")

    init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        super.init()
    }

    func request(_ json: String, reply: @escaping (String) -> Void) {
        let done = XPCReply(reply)
        let dir = stateDirectory
        // claim.wait blocks for up to a minute: never on the XPC queue.
        DispatchQueue.global(qos: .userInitiated).async {
            done.call(Self.answer(json, stateDirectory: dir))
        }
    }

    static func answer(_ json: String, stateDirectory: URL) -> String {
        let core = GoCoreEngine.shared
        switch XPCRequestPolicy.decide(json, stateDir: stateDirectory.path) {
        case .forward(let request):
            return core.request(request) ?? #"{"ok":false,"error":"no reply from the core"}"#
        case .hasConfig(let check):
            return XPCRequestPolicy.hasConfigReply(core.request(check))
        case .migrateCheck(let check):
            // The handover token is root-only (migration/token, 0600); the
            // extension runs as root and hands it only to a peer that passed
            // the code-signing requirement.
            let tokenURL = stateDirectory.appendingPathComponent("migration/token")
            let token = (try? String(contentsOf: tokenURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return XPCRequestPolicy.migrateCheckReply(core.request(check), token: token)
        case .migrateState:
            return XPCRequestPolicy.migrateStateReply(
                try? Data(contentsOf: stateDirectory.appendingPathComponent("migration/state.json")),
                daemonInstalled: ExtensionStartGuard.daemonPresence() != .absent)
        case .refuse(let reply):
            return reply
        }
    }
}

/// Carries the XPC reply block into another queue; it is called once.
private struct XPCReply: @unchecked Sendable {
    let call: (String) -> Void
    init(_ call: @escaping (String) -> Void) { self.call = call }
}
