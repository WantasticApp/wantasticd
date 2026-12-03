import Foundation
import WantasticKit

/// The reads whose last good reply is cached for offline display.
public enum ReadKey: Hashable, Sendable {
    case dashboard, peers, peer(String), peerStats(String), account, subscription

    var cacheKey: String {
        switch self {
        case .dashboard: return "GetTenantDashboardSummary"
        case .peers: return "ListTenantPeers"
        case .peer(let id): return "GetTenantPeer:" + id
        case .peerStats(let id): return "GetTenantPeerStats:" + id
        case .account: return "GetTenantAccount"
        case .subscription: return "GetSubscriptionStatus"
        }
    }
}

/// A value from the response cache and when it was fetched.
public struct Cached<Value: Sendable>: Sendable {
    public let value: Value
    public let savedAt: Date

    public init(value: Value, savedAt: Date) {
        self.value = value
        self.savedAt = savedAt
    }
}

/// The console's RPCs Phase 1 uses, one typed call each, with the
/// service/method pairs the web console sends
/// (docs/native-console-plan.md §6). Stores depend on this protocol; tests
/// use a fake.
public protocol PortalAPI: Sendable {
    // Sign-in, on the anonymous socket.
    func login(_ request: LoginRequest) async throws -> LoginResponse
    func send2FACode(tenantID: String, channel: String) async throws -> Send2FACodeReply
    func requestPasswordReset(email: String, captchaID: String, captchaAnswer: String) async throws -> PasswordResetStart
    func verifyResetCode(resetToken: String, code: String) async throws -> PasswordResetStep
    func resetPassword(verifiedToken: String, newPassword: String) async throws -> PasswordResetStep

    // Reads.
    func dashboardSummary() async throws -> DashboardSummary
    func peers() async throws -> [Peer]
    func peer(id: String) async throws -> Peer
    func peerStats(id: String) async throws -> PeerStats
    func account() async throws -> AccountInfo
    func subscription() async throws -> SubscriptionStatus
    /// The last good reply of a read, decoded, for offline display.
    func cachedReply(_ key: ReadKey) async -> (data: Data, savedAt: Date)?

    // Writes, each from a user action.
    func renamePeer(id: String, name: String) async throws
    func removePeer(id: String) async throws
    func setPeerNotes(id: String, notes: String) async throws
    func setPeerNotification(id: String, enabled: Bool) async throws -> Bool
    func ping(id: String, count: Int) async throws -> PingSummary
    func deleteAccount(confirmEmail: String, password: String) async throws

    // Live updates for an open device page.
    func subscribe(peerID: String) async
    func unsubscribe(peerID: String) async
}

/// Decoding of replies, shared by the live API and the cache.
public enum PortalDecode {
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder.console.decode(T.self, from: data)
        } catch {
            throw ConsoleError.badReply
        }
    }

    public static func dashboard(_ data: Data) throws -> DashboardSummary { try decode(DashboardSummary.self, data) }
    public static func peers(_ data: Data) throws -> [Peer] { try decode(PeerList.self, data).peers }
    public static func peer(_ data: Data) throws -> Peer {
        guard let peer = try decode(PeerReply.self, data).peer else { throw ConsoleError.refused("The requested resource was not found.") }
        return peer
    }
    public static func peerStats(_ data: Data) throws -> PeerStats { try decode(PeerStatsReply.self, data).stats ?? PeerStats() }
    public static func account(_ data: Data) throws -> AccountInfo { try decode(AccountInfo.self, data) }
    public static func subscription(_ data: Data) throws -> SubscriptionStatus { try decode(SubscriptionStatus.self, data) }
}

extension PortalAPI {
    /// The cached value of a read, decoded with `decode`.
    public func lastGood<T: Sendable>(_ key: ReadKey, _ decode: @Sendable (Data) throws -> T) async -> Cached<T>? {
        guard let hit = await cachedReply(key), let value = try? decode(hit.data) else { return nil }
        return Cached(value: value, savedAt: hit.savedAt)
    }
}

/// The real API over the console socket.
public struct LivePortalAPI: PortalAPI {
    static let portal = "TenantPortalService"
    static let peerService = "TenantPeerService"
    static let billing = "TenantBillingService"

    private let connection: ConsoleConnection
    private let cache: ResponseCache
    private let offlineWait: Duration

    /// `offlineWait`: how long a call waits for the socket while it is
    /// already reconnecting (offline) before the screen falls back to its
    /// cache.
    public init(connection: ConsoleConnection, cache: ResponseCache, offlineWait: Duration = .seconds(3)) {
        self.connection = connection
        self.cache = cache
        self.offlineWait = offlineWait
    }

    // MARK: Sign-in

    public func login(_ request: LoginRequest) async throws -> LoginResponse {
        try await call(Self.portal, "TenantLogin", request, retry: false, as: LoginResponse.self)
    }

    public func send2FACode(tenantID: String, channel: String) async throws -> Send2FACodeReply {
        try await call(Self.portal, "Send2FACode", ["tenant_id": tenantID, "channel": channel], retry: false,
                       as: Send2FACodeReply.self)
    }

    public func requestPasswordReset(email: String, captchaID: String, captchaAnswer: String) async throws -> PasswordResetStart {
        var body = ["email": email]
        if !captchaID.isEmpty {
            body["captcha_id"] = captchaID
            body["captcha_answer"] = captchaAnswer.trimmingCharacters(in: .whitespaces)
        }
        return try await call(Self.portal, "RequestPasswordReset", body, retry: false, as: PasswordResetStart.self)
    }

    public func verifyResetCode(resetToken: String, code: String) async throws -> PasswordResetStep {
        try await call(Self.portal, "VerifyResetCode", ["reset_token": resetToken, "verification_code": code],
                       retry: false, as: PasswordResetStep.self)
    }

    public func resetPassword(verifiedToken: String, newPassword: String) async throws -> PasswordResetStep {
        try await call(Self.portal, "ResetPassword", ["verified_token": verifiedToken, "new_password": newPassword],
                       retry: false, as: PasswordResetStep.self)
    }

    // MARK: Reads

    public func dashboardSummary() async throws -> DashboardSummary {
        try await read(.dashboard, Self.portal, "GetTenantDashboardSummary", [:], PortalDecode.dashboard)
    }

    public func peers() async throws -> [Peer] {
        try await read(.peers, Self.peerService, "ListTenantPeers", [:], PortalDecode.peers)
    }

    public func peer(id: String) async throws -> Peer {
        try await read(.peer(id), Self.peerService, "GetTenantPeer", ["peer_id": id], PortalDecode.peer)
    }

    public func peerStats(id: String) async throws -> PeerStats {
        try await read(.peerStats(id), Self.peerService, "GetTenantPeerStats", ["peer_id": id], PortalDecode.peerStats)
    }

    public func account() async throws -> AccountInfo {
        try await read(.account, Self.portal, "GetTenantAccount", [:], PortalDecode.account)
    }

    public func subscription() async throws -> SubscriptionStatus {
        try await read(.subscription, Self.billing, "GetSubscriptionStatus", [:], PortalDecode.subscription)
    }

    public func cachedReply(_ key: ReadKey) async -> (data: Data, savedAt: Date)? {
        guard let tenant = await connection.tenantID else { return nil }
        return cache.read(tenant: tenant, key: key.cacheKey)
    }

    // MARK: Writes

    public func renamePeer(id: String, name: String) async throws {
        let reply = try await call(Self.peerService, "UpdateTenantPeer", ["peer_id": id, "name": name], retry: false,
                                   as: ActionReply.self)
        try Self.check(reply)
    }

    public func removePeer(id: String) async throws {
        let reply = try await call(Self.peerService, "RemoveTenantPeer", ["peer_id": id], retry: false, as: ActionReply.self)
        try Self.check(reply)
    }

    public func setPeerNotes(id: String, notes: String) async throws {
        let reply = try await call(Self.peerService, "UpdateTenantPeerNotes", ["peer_id": id, "notes": notes], retry: false,
                                   as: ActionReply.self)
        try Self.check(reply)
    }

    public func setPeerNotification(id: String, enabled: Bool) async throws -> Bool {
        let body = try JSONSerialization.data(withJSONObject: ["peer_id": id, "enabled": enabled])
        let data = try await raw(Self.peerService, "SetPeerNotification", body, retry: false)
        let reply = try PortalDecode.decode(NotificationReply.self, data)
        if !reply.success && !reply.message.isEmpty { throw ConsoleError.refused(reply.message) }
        return reply.notificationEnabled
    }

    public func ping(id: String, count: Int) async throws -> PingSummary {
        let body = try JSONSerialization.data(withJSONObject: ["peer_id": id, "count": count, "timeout_ms": 1000])
        let client = try await readyClient()
        let stream = try await client.stream(Self.peerService, "PingTenantPeer", json: body,
                                             timeout: .seconds(max(10, count * 2 + 5)))
        var events: [PingEvent] = []
        for try await item in stream {
            if let event = try? PortalDecode.decode(PingEvent.self, item) { events.append(event) }
        }
        if events.isEmpty { throw ConsoleError.badReply }
        return PingSummary.from(events)
    }

    public func deleteAccount(confirmEmail: String, password: String) async throws {
        var body = ["confirm_email": confirmEmail]
        if !password.isEmpty { body["password"] = password }
        let reply = try await call(Self.portal, "DeleteTenantAccount", body, retry: false, as: ActionReply.self)
        try Self.check(reply)
    }

    // MARK: Live

    public func subscribe(peerID: String) async {
        await connection.subscribe(peerID: peerID)
    }

    public func unsubscribe(peerID: String) async {
        await connection.unsubscribe(peerID: peerID)
    }

    // MARK: Plumbing

    static func check(_ reply: ActionReply) throws {
        guard reply.success else {
            throw ConsoleError.refused(reply.message.isEmpty ? "Request failed" : reply.message)
        }
    }

    private func call<T: Decodable>(_ service: String, _ method: String, _ body: some Encodable & Sendable,
                                    retry: Bool, as type: T.Type) async throws -> T {
        let json = try JSONEncoder.console.encode(body)
        return try PortalDecode.decode(T.self, try await raw(service, method, json, retry: retry))
    }

    /// A read: retried once on a dropped socket, cached when good.
    private func read<T>(_ key: ReadKey, _ service: String, _ method: String, _ body: [String: String],
                         _ decode: (Data) throws -> T) async throws -> T {
        let json = try JSONSerialization.data(withJSONObject: body)
        let data = try await raw(service, method, json, retry: true)
        let value = try decode(data)
        if let tenant = await connection.tenantID {
            cache.write(data, tenant: tenant, key: key.cacheKey)
        }
        return value
    }

    /// A call; a read is retried once when the socket dropped during the
    /// call (not when no socket came up in time: the screen then shows the
    /// cache at once).
    private func raw(_ service: String, _ method: String, _ json: Data, retry: Bool) async throws -> Data {
        let client = try await readyClient()
        do {
            return try await client.call(service, method, json: json)
        } catch let error as ConsoleError where retry && error == .connectionLost {
            return try await readyClient().call(service, method, json: json)
        }
    }

    /// The ready client. While the socket is already reconnecting (offline)
    /// it waits only briefly, so the screens fall back to the cache quickly.
    private func readyClient() async throws -> ConsoleClient {
        if case .reconnecting = await connection.state {
            return try await connection.currentClient(timeout: offlineWait)
        }
        return try await connection.currentClient()
    }
}
