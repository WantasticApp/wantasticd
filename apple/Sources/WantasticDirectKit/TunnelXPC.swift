import Foundation

/// The system extension's XPC service (NEMachServiceName), reachable while
/// no tunnel runs (docs/macos-native-migration.md 1.4). In the direct
/// flavour the app never reads tunnel state from files: the extension runs
/// as root and keeps it in the daemon's directory.
@objc public protocol WantasticTunnelXPC {
    /// One core request (the `wt_request` JSON). Only XPCRequestPolicy's ops
    /// are answered.
    func request(_ json: String, reply: @escaping (String) -> Void)
}

/// Which requests the XPC service forwards to its core, and how. The Mach
/// service is in the global namespace, so the listener also checks every
/// peer's code signature (DirectFlavour.appPeerRequirement).
public enum XPCRequestPolicy {
    /// Ops forwarded as they are.
    public static let forwarded: Set<String> = ["status", "accounts", "version", "config.from_claim"]
    /// Ops whose state directory is forced to the extension's own: a claim
    /// signs with the extension's device ID, never the app's.
    public static let stateDirOps: Set<String> = ["claim.wait", "state.check"]

    public enum Decision: Equatable, Sendable {
        /// Send this JSON to the core.
        case forward(String)
        /// has_config: answer from state.check's signed_in.
        case hasConfig(String)
        /// migrate.check: state.check, then the handover token.
        case migrateCheck(String)
        /// migrate.state: the daemon's migration/state.json, which only
        /// the root extension can read.
        case migrateState
        case refuse(String)
    }

    public static func decide(_ json: String, stateDir: String) -> Decision {
        guard let data = json.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let op = object["op"] as? String
        else { return .refuse(#"{"ok":false,"error":"bad request"}"#) }
        let stateCheck = encode(["op": "state.check", "state_dir": stateDir])
        switch op {
        case "has_config":
            return .hasConfig(stateCheck)
        case "migrate.check":
            return .migrateCheck(stateCheck)
        case "migrate.state":
            return .migrateState
        case _ where stateDirOps.contains(op):
            object["state_dir"] = stateDir
            return .forward(encode(object))
        case _ where forwarded.contains(op):
            return .forward(json)
        default:
            return .refuse(encode(["ok": false, "error": "op \(op) is not available over XPC"]))
        }
    }

    /// The has_config reply from a state.check reply.
    public static func hasConfigReply(_ stateCheckReply: String?) -> String {
        let object = stateCheckReply.flatMap { $0.data(using: .utf8) }
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        guard let object, object["ok"] as? Bool == true else {
            return encode(["ok": false, "error": (object?["error"] as? String) ?? "state check failed"])
        }
        return encode(["ok": true, "signed_in": object["signed_in"] as? Bool ?? false])
    }

    /// The migrate.check reply: the state must be signed in, then the token
    /// (read by the root extension from migration/token) is returned.
    public static func migrateCheckReply(_ stateCheckReply: String?, token: String?) -> String {
        let object = stateCheckReply.flatMap { $0.data(using: .utf8) }
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        guard let object, object["ok"] as? Bool == true else {
            return encode(["ok": false, "error": (object?["error"] as? String) ?? "state check failed"])
        }
        guard object["signed_in"] as? Bool == true else {
            return encode(["ok": false, "error": "the daemon's state is not signed in"])
        }
        guard let token, token.count == 64 else {
            return encode(["ok": false, "error": "no handover token"])
        }
        return encode(["ok": true, "token": token, "public_key": object["public_key"] as? String ?? ""])
    }

    /// The migrate.state reply from the state file's bytes (no secrets in
    /// it); "idle" when there is none. daemonInstalled is the extension's
    /// own check of the daemon's LaunchDaemon plist (true when it could not
    /// tell), so the app knows about a daemon that does not answer.
    public static func migrateStateReply(_ file: Data?, daemonInstalled: Bool) -> String {
        guard let file else {
            return encode(["ok": true, "state": "idle", "daemon_installed": daemonInstalled])
        }
        guard let s = try? JSONDecoder().decode(DaemonMigrationState.self, from: file) else {
            return encode(["ok": false, "error": "unreadable migration state", "daemon_installed": daemonInstalled])
        }
        var out: [String: Any] = ["ok": true, "state": s.state.rawValue, "daemon_installed": daemonInstalled]
        if let e = s.lastError { out["last_error"] = e }
        if let a = s.alwaysOn { out["always_on"] = a }
        if let r = s.rollingBack { out["rolling_back"] = r }
        return encode(out)
    }

    /// The state from a migrate.state reply.
    public static func parseMigrateState(_ reply: String?) -> DaemonMigrationState? {
        guard let data = reply?.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["ok"] as? Bool == true
        else { return nil }
        return try? JSONDecoder().decode(DaemonMigrationState.self, from: data)
    }

    static func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
