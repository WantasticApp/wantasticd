import Foundation

/// The operations of the core's request API (CONTRACT A.6). They mirror the
/// daemon's localhost endpoints in internal/agent/api.go one to one.
public enum ProviderOp: String, Codable, Sendable, CaseIterable {
    case status
    case connect
    case disconnect
    case exitStatus = "exitnode.status"
    case exitOffer = "exitnode.offer"
    case exitJumpTo = "exitnode.jumpto"
    case exitComeback = "exitnode.comeback"
    case localAccess = "localaccess"
    case ping
    case accounts
    case accountsAdd = "accounts.add"
    case accountsUse = "accounts.use"
    case accountsRemove = "accounts.remove"
    case accountsRename = "accounts.rename"
    /// Support data: the core's last log lines and per-peer P2P state, no
    /// private keys (docs/embed-core-contract.md, core ops).
    case diagnostics
    /// The extension's own memory (`phys_footprint`, and on iOS what is left
    /// before the system's limit). Answered by the extension in Swift, not by
    /// the core (apple/ios/APP_PLAN.md section 5.2).
    case hostMemory = "host.memory"
}

/// One request: `{"op": "<op>", ...args}`. Arguments an op does not take
/// stay nil and are left out of the JSON.
public struct ProviderRequest: Codable, Equatable, Sendable {
    public var op: ProviderOp
    /// exitnode.offer, localaccess.
    public var enabled: Bool?
    /// exitnode.jumpto (the exit node), ping (one target; nil pings every peer).
    public var ip: String?
    /// exitnode.jumpto: how long the core waits for the exit to turn active
    /// before it answers.
    public var waitMs: Int?
    /// ping: echoes per target.
    public var count: Int?
    /// ping: gap between echoes and the wait for each reply, as the daemon's
    /// `interval` and `timeout` query parameters.
    public var intervalMs: Int?
    public var timeoutMs: Int?
    /// accounts.use, accounts.remove, accounts.rename.
    public var id: String?
    /// accounts.add (optional), accounts.rename.
    public var name: String?
    /// accounts.add: the server of the new account (optional).
    public var server: String?

    enum CodingKeys: String, CodingKey {
        case op, enabled, ip, waitMs = "wait_ms", count, intervalMs = "interval_ms", timeoutMs = "timeout_ms"
        case id, name, server
    }

    public init(op: ProviderOp, enabled: Bool? = nil, ip: String? = nil, waitMs: Int? = nil, count: Int? = nil,
                intervalMs: Int? = nil, timeoutMs: Int? = nil, id: String? = nil, name: String? = nil,
                server: String? = nil) {
        self.op = op
        self.enabled = enabled
        self.ip = ip
        self.waitMs = waitMs
        self.count = count
        self.intervalMs = intervalMs
        self.timeoutMs = timeoutMs
        self.id = id
        self.name = name
        self.server = server
    }

    public static let status = ProviderRequest(op: .status)
    public static let connect = ProviderRequest(op: .connect)
    public static let disconnect = ProviderRequest(op: .disconnect)
    public static let exitStatus = ProviderRequest(op: .exitStatus)
    public static let exitComeback = ProviderRequest(op: .exitComeback)
    public static let accounts = ProviderRequest(op: .accounts)
    public static let diagnostics = ProviderRequest(op: .diagnostics)
    public static let hostMemory = ProviderRequest(op: .hostMemory)

    public static func exitOffer(_ enabled: Bool) -> ProviderRequest {
        ProviderRequest(op: .exitOffer, enabled: enabled)
    }

    public static func exitJumpTo(ip: String, waitMs: Int) -> ProviderRequest {
        ProviderRequest(op: .exitJumpTo, ip: ip, waitMs: waitMs)
    }

    public static func localAccess(_ enabled: Bool) -> ProviderRequest {
        ProviderRequest(op: .localAccess, enabled: enabled)
    }

    public static func ping(ip: String? = nil, count: Int, intervalMs: Int? = nil, timeoutMs: Int? = nil)
        -> ProviderRequest {
        ProviderRequest(op: .ping, ip: ip, count: count, intervalMs: intervalMs, timeoutMs: timeoutMs)
    }

    public static func accountsAdd(name: String? = nil, server: String? = nil) -> ProviderRequest {
        ProviderRequest(op: .accountsAdd, name: name, server: server)
    }

    public static func accountsUse(id: String) -> ProviderRequest {
        ProviderRequest(op: .accountsUse, id: id)
    }

    public static func accountsRemove(id: String) -> ProviderRequest {
        ProviderRequest(op: .accountsRemove, id: id)
    }

    public static func accountsRename(id: String, name: String) -> ProviderRequest {
        ProviderRequest(op: .accountsRename, id: id, name: name)
    }
}
