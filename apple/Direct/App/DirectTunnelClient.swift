import Foundation
import WantasticDirectKit

/// The app's side of the system extension's XPC service. In the direct
/// flavour the extension runs as root with its state in the daemon's
/// directory, which the app cannot read: sign-in checks, claims and the
/// migration check all go through here (docs/macos-native-migration.md 1.4).
final class DirectTunnelClient: @unchecked Sendable {
    static let shared = DirectTunnelClient()

    private let lock = NSLock()
    private var connection: NSXPCConnection?

    private func proxy(onError: @escaping @Sendable (Error) -> Void) -> WantasticTunnelXPC? {
        lock.lock()
        defer { lock.unlock() }
        if connection == nil {
            let c = NSXPCConnection(machServiceName: DirectFlavour.machServiceName, options: .privileged)
            c.setCodeSigningRequirement(DirectFlavour.tunnelPeerRequirement)
            c.remoteObjectInterface = NSXPCInterface(with: WantasticTunnelXPC.self)
            c.invalidationHandler = { [weak self] in
                self?.lock.lock()
                self?.connection = nil
                self?.lock.unlock()
            }
            c.resume()
            connection = c
        }
        return connection?.remoteObjectProxyWithErrorHandler(onError) as? WantasticTunnelXPC
    }

    /// One request; nil when the extension does not answer (not activated
    /// yet, or not approved).
    func request(_ json: String) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let once = Once(cont)
            guard let p = proxy(onError: { _ in once.resume(nil) }) else {
                return once.resume(nil)
            }
            p.request(json) { once.resume($0) }
        }
    }

    /// The blocking form for ClaimWaiter, which runs on its own thread.
    func requestSync(_ json: String, timeout: TimeInterval = 330) -> String? {
        let box = ResultBox()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            box.set(await self.request(json))
            sem.signal()
        }
        return sem.wait(timeout: .now() + timeout) == .success ? box.get() : nil
    }

    /// Whether the extension's core has an account configuration; nil when
    /// it cannot be asked.
    func hasConfig() -> Bool? {
        guard let reply = requestSync(#"{"op":"has_config"}"#, timeout: 10),
              let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any],
              object["ok"] as? Bool == true
        else { return nil }
        return object["signed_in"] as? Bool
    }

    /// The daemon's migration state as the root extension reads it; nil when
    /// the extension does not answer.
    func migrationState() async -> DaemonMigrationState? {
        XPCRequestPolicy.parseMigrateState(await request(#"{"op":"migrate.state"}"#))
    }

    /// migrate.check: the handover token, or the extension's error.
    func migrateCheck() async throws -> String {
        guard let reply = await request(#"{"op":"migrate.check"}"#) else {
            throw DirectError("the Wantastic system extension does not answer")
        }
        let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any] ?? [:]
        guard object["ok"] as? Bool == true, let token = object["token"] as? String else {
            throw DirectError(object["error"] as? String ?? "migration check failed")
        }
        return token
    }
}

struct DirectError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Resumes a continuation once (an XPC error handler and a reply can both fire).
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<String?, Never>?
    init(_ cont: CheckedContinuation<String?, Never>) { self.cont = cont }
    func resume(_ value: String?) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ v: String?) { lock.lock(); value = v; lock.unlock() }
    func get() -> String? { lock.lock(); defer { lock.unlock() }; return value }
}
