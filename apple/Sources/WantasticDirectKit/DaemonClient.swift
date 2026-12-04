import Foundation

/// The daemon's handover endpoints (`/api/migration/*` on 127.0.0.1,
/// docs/macos-native-migration.md 2.4 steps 3-6). Every call carries the
/// handover token, which the app gets from its own system extension over
/// XPC (never from the daemon's unauthenticated API). URLSession sends no
/// Origin header, which the daemon refuses.
public enum DaemonOp: String, Sendable, CaseIterable {
    case ready, release, commit, abort
}

public enum DaemonClientError: Error, Equatable, Sendable {
    case noDaemon
    case status(Int, String)
}

public protocol HTTPPoster: Sendable {
    func send(_ url: URL, method: String, headers: [String: String]) async throws -> (Int, Data)
}

public struct URLSessionPoster: HTTPPoster {
    public init() {}
    public func send(_ url: URL, method: String, headers: [String: String]) async throws -> (Int, Data) {
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

public struct DaemonClient: Sendable {
    public static let tokenHeader = "X-Wantastic-Migration"

    let poster: any HTTPPoster
    let port: @Sendable () -> String?

    public init(poster: any HTTPPoster = URLSessionPoster(),
                port: @escaping @Sendable () -> String? = { DaemonClient.readPort() }) {
        self.poster = poster
        self.port = port
    }

    /// The daemon's port file (default 9034 when it has none).
    public static func readPort(_ url: URL = DirectFlavour.ipcPortFile) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "9034" }
        let port = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(port).map(String.init) ?? "9034"
    }

    /// Calls op; throws on anything but 200, with the daemon's error text.
    public func call(_ op: DaemonOp, token: String) async throws {
        guard let port = port(), let url = URL(string: "http://127.0.0.1:\(port)/api/migration/\(op.rawValue)") else {
            throw DaemonClientError.noDaemon
        }
        let (code, data) = try await poster.send(url, method: "POST", headers: [Self.tokenHeader: token])
        guard code == 200 else {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw DaemonClientError.status(code, object?["error"] as? String ?? "")
        }
    }

    /// The daemon's migration state from its read-only `/api/status` (the
    /// state file is in a root-only directory the sandboxed app cannot
    /// read). nil when no daemon answers; idle when it reports none.
    public func migrationState() async -> DaemonMigrationState? {
        guard let port = port(), let url = URL(string: "http://127.0.0.1:\(port)/api/status"),
              let reply = try? await poster.send(url, method: "GET", headers: [:]), reply.0 == 200,
              let object = (try? JSONSerialization.jsonObject(with: reply.1)) as? [String: Any]
        else { return nil }
        guard let migration = object["migration"],
              let raw = try? JSONSerialization.data(withJSONObject: migration),
              let state = try? JSONDecoder().decode(DaemonMigrationState.self, from: raw)
        else { return DaemonMigrationState(state: .idle) }
        return state
    }
}
