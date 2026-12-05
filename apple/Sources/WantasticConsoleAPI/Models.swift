import Foundation
import WantasticKit

// The console replies Phase 1 reads (api/proto/overlay.proto in
// ISPApp-TunnelHub). Keys arrive snake_case and are converted to camelCase
// by `JSONDecoder.console`. Every field decodes leniently with a default:
// replies come from protojson (int64 as strings, RFC 3339 times, zero values
// omitted) or from encoding/json (numbers, {seconds,nanos}, zero values
// present), so a strict model would fail on the first such field.

/// The plan tier. protojson sends `"TIER_FREE"`, encoding/json `0`, and
/// the billing fallback `"FREE"`.
public enum AccountTier: String, Sendable, Equatable, Decodable {
    case free, standard, premium, enterprise, unknown

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Int.self) {
            self = [0: .free, 1: .standard, 2: .premium, 3: .enterprise][n] ?? .unknown
            return
        }
        let text = ((try? c.decode(String.self)) ?? "").lowercased()
        let bare = text.hasPrefix("tier_") ? String(text.dropFirst(5)) : text
        self = AccountTier(rawValue: bare) ?? (bare.isEmpty ? .free : .unknown)
    }
}

/// One port of the hub's scan of a device (`discovered_ports`).
public struct DiscoveredPort: Sendable, Equatable, Hashable, Decodable {
    public var port: Int
    public var service: String
    public var `protocol`: String
    public var isWebpage: Bool

    public init(port: Int, service: String = "", protocol: String = "tcp", isWebpage: Bool = false) {
        self.port = port
        self.service = service
        self.protocol = `protocol`
        self.isWebpage = isWebpage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        port = Int(c.lenient(.port, FlexInt64(0)).value)
        service = c.lenient(.service, "")
        `protocol` = c.lenient(.protocol, "")
        isWebpage = c.lenient(.isWebpage, false)
    }

    private enum CodingKeys: String, CodingKey { case port, service, `protocol`, isWebpage }
}

public struct OSFingerprint: Sendable, Equatable, Decodable {
    public var osFamily: String
    public var osVersion: String
    public var vendor: String
    public var deviceType: String
    public var model: String

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        osFamily = c.lenient(.osFamily, "")
        osVersion = c.lenient(.osVersion, "")
        vendor = c.lenient(.vendor, "")
        deviceType = c.lenient(.deviceType, "")
        model = c.lenient(.model, "")
    }

    private enum CodingKeys: String, CodingKey { case osFamily, osVersion, vendor, deviceType, model }

    /// "RouterOS 7.15", "Linux", or "" when nothing was detected.
    public var summary: String {
        let name = [vendor, osFamily].first { !$0.isEmpty } ?? ""
        return [name, osVersion].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// One device of the account (`Peer`).
public struct Peer: Sendable, Equatable, Identifiable, Decodable {
    public var id: String
    public var accountId: String
    public var name: String
    public var publicKey: String
    public var assignedIp: String
    public var allowedIps: [String]
    public var createdAt: Date?
    public var lastHandshake: Date?
    public var lastSeenAt: Date?
    public var lastOnlineAt: Date?
    public var isOnline: Bool
    public var rxBytes: Int64
    public var txBytes: Int64
    public var tags: [String]
    public var endpoint: String
    public var endpointCountryCode: String
    public var endpointCountryName: String
    public var notes: String
    public var clientType: String
    public var deviceFamily: String
    public var notificationEnabled: Bool
    public var isShared: Bool
    public var ownerName: String
    public var viewerCanWrite: Bool
    public var hasWinbox: Bool
    public var fingerprint: OSFingerprint?
    /// The hub's port scan of the device (web page and Winbox detection).
    public var discoveredPorts: [DiscoveredPort] = []

    public init(id: String, name: String = "", publicKey: String = "", assignedIp: String = "", isOnline: Bool = false,
                lastSeenAt: Date? = nil, tags: [String] = [], rxBytes: Int64 = 0, txBytes: Int64 = 0) {
        self.id = id
        accountId = ""
        self.name = name
        self.publicKey = publicKey
        self.assignedIp = assignedIp
        allowedIps = []
        self.isOnline = isOnline
        self.lastSeenAt = lastSeenAt
        self.tags = tags
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        endpoint = ""
        endpointCountryCode = ""
        endpointCountryName = ""
        notes = ""
        clientType = ""
        deviceFamily = ""
        notificationEnabled = false
        isShared = false
        ownerName = ""
        viewerCanWrite = false
        hasWinbox = false
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id, "")
        accountId = c.lenient(.accountId, "")
        name = c.lenient(.name, "")
        publicKey = c.lenient(.publicKey, "")
        assignedIp = c.lenient(.assignedIp, "")
        allowedIps = c.lenient(.allowedIps, [])
        createdAt = (c.lenient(.createdAt) as FlexDate?)?.date
        lastHandshake = (c.lenient(.lastHandshake) as FlexDate?)?.date
        lastSeenAt = (c.lenient(.lastSeenAt) as FlexDate?)?.date
        lastOnlineAt = (c.lenient(.lastOnlineAt) as FlexDate?)?.date
        isOnline = c.lenient(.isOnline, false)
        rxBytes = c.lenient(.rxBytes, FlexInt64(0)).value
        txBytes = c.lenient(.txBytes, FlexInt64(0)).value
        tags = c.lenient(.tags, [])
        endpoint = c.lenient(.endpoint, "")
        endpointCountryCode = c.lenient(.endpointCountryCode, "")
        endpointCountryName = c.lenient(.endpointCountryName, "")
        notes = c.lenient(.notes, "")
        clientType = c.lenient(.clientType, "")
        deviceFamily = c.lenient(.deviceFamily, "")
        notificationEnabled = c.lenient(.notificationEnabled, false)
        isShared = c.lenient(.isShared, false)
        ownerName = c.lenient(.ownerName, "")
        viewerCanWrite = c.lenient(.viewerCanWrite, false)
        hasWinbox = c.lenient(.hasWinbox, false)
        fingerprint = c.lenient(.fingerprint)
        discoveredPorts = c.lenient(.discoveredPorts, [])
    }

    private enum CodingKeys: String, CodingKey {
        case id, accountId, name, publicKey, assignedIp, allowedIps, createdAt, lastHandshake, lastSeenAt, lastOnlineAt
        case isOnline, rxBytes, txBytes, tags, endpoint, endpointCountryCode, endpointCountryName, notes, clientType
        case deviceFamily, notificationEnabled, isShared, ownerName, viewerCanWrite, hasWinbox, fingerprint
        case discoveredPorts
    }

    /// The name to show: the device name, else its VPN IP, else its id.
    public var displayName: String {
        if !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        return assignedIp.isEmpty ? id : assignedIp
    }

    /// When the device was last seen, for "Offline 3 h".
    public var lastSeen: Date? { lastSeenAt ?? lastHandshake }
}

struct PeerList: Decodable {
    var peers: [Peer]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        peers = c.lenient(.peers, [])
    }
    private enum CodingKeys: String, CodingKey { case peers }
}

struct PeerReply: Decodable {
    var peer: Peer?
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        peer = c.lenient(.peer)
    }
    private enum CodingKeys: String, CodingKey { case peer }
}

public struct PeerStats: Sendable, Equatable, Decodable {
    public var peerId: String
    public var rxBytes: Int64
    public var txBytes: Int64
    public var lastHandshake: Date?
    public var isOnline: Bool
    public var fingerprint: OSFingerprint?

    public init(peerId: String = "", rxBytes: Int64 = 0, txBytes: Int64 = 0, lastHandshake: Date? = nil, isOnline: Bool = false) {
        self.peerId = peerId
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.lastHandshake = lastHandshake
        self.isOnline = isOnline
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        peerId = c.lenient(.peerId, "")
        rxBytes = c.lenient(.rxBytes, FlexInt64(0)).value
        txBytes = c.lenient(.txBytes, FlexInt64(0)).value
        lastHandshake = (c.lenient(.lastHandshake) as FlexDate?)?.date
        isOnline = c.lenient(.isOnline, false)
        fingerprint = c.lenient(.fingerprint)
    }

    private enum CodingKeys: String, CodingKey { case peerId, rxBytes, txBytes, lastHandshake, isOnline, fingerprint }
}

struct PeerStatsReply: Decodable {
    var stats: PeerStats?
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stats = c.lenient(.stats)
    }
    private enum CodingKeys: String, CodingKey { case stats }
}

// MARK: - Dashboard

public struct FleetUptimeBar: Sendable, Equatable, Decodable {
    public var slotStart: Date
    /// 0…1; -1 when no device existed during the slot (no data).
    public var score: Double
    public var status: String
    public var totalPeers: Int
    public var onlinePeers: Int

    public init(slotStart: Date, score: Double, status: String = "", totalPeers: Int = 0, onlinePeers: Int = 0) {
        self.slotStart = slotStart
        self.score = score
        self.status = status
        self.totalPeers = totalPeers
        self.onlinePeers = onlinePeers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let ms = c.lenient(.slotStartMs, FlexInt64(0)).value
        slotStart = Date(timeIntervalSince1970: Double(ms) / 1000)
        // protojson omits a zero score: a missing score is 0 (all offline).
        score = c.lenient(.score, 0.0)
        status = c.lenient(.status, "")
        totalPeers = c.lenient(.totalPeers, 0)
        onlinePeers = c.lenient(.onlinePeers, 0)
    }

    private enum CodingKeys: String, CodingKey { case slotStartMs, score, status, totalPeers, onlinePeers }

    /// A slot with data: a score in 0…1 (the hub sends -1 and "unknown"
    /// for slots in which no device existed).
    public var hasData: Bool { score >= 0 && status != "unknown" }
}

public struct FleetUptime: Sendable, Equatable, Decodable {
    public var windowDays: Int
    public var overallPercent: Double
    public var bars: [FleetUptimeBar]
    public var onlineNow: Int

    public init(windowDays: Int = 30, overallPercent: Double = 0, bars: [FleetUptimeBar] = [], onlineNow: Int = 0) {
        self.windowDays = windowDays
        self.overallPercent = overallPercent
        self.bars = bars
        self.onlineNow = onlineNow
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windowDays = c.lenient(.windowDays, 0)
        overallPercent = c.lenient(.overallPercent, 0.0)
        bars = c.lenient(.bars, [])
        onlineNow = c.lenient(.onlineNow, 0)
    }

    private enum CodingKeys: String, CodingKey { case windowDays, overallPercent, bars, onlineNow }

    /// Fleet uptime in percent, averaging only the slots that have data:
    /// days with no handshake history are skipped, not counted as down
    /// (the hub's `overall_percent` drags low when history is shorter than
    /// the window). nil when no slot has data.
    public var percentSkippingNoData: Double? {
        let scored = bars.filter(\.hasData)
        guard !scored.isEmpty else { return nil }
        return scored.map(\.score).reduce(0, +) / Double(scored.count) * 100
    }

    /// How many slots had data.
    public var daysWithData: Int { bars.filter(\.hasData).count }
}

public struct DashboardActivity: Sendable, Equatable, Identifiable, Decodable {
    public var id: String
    /// "ssh" | "winbox" | "login"
    public var type: String
    public var title: String
    public var subtitle: String
    /// "active" | "ended"
    public var state: String
    public var timestamp: Date?
    public var peerName: String

    public init(id: String, type: String, title: String, subtitle: String = "", state: String = "ended",
                timestamp: Date? = nil, peerName: String = "") {
        self.id = id
        self.type = type
        self.title = title
        self.subtitle = subtitle
        self.state = state
        self.timestamp = timestamp
        self.peerName = peerName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id, UUID().uuidString)
        type = c.lenient(.type, "")
        title = c.lenient(.title, "")
        subtitle = c.lenient(.subtitle, "")
        state = c.lenient(.state, "")
        let ms = c.lenient(.timestampMs, FlexInt64(0)).value
        timestamp = ms > 0 ? Date(timeIntervalSince1970: Double(ms) / 1000) : nil
        peerName = c.lenient(.peerName, "")
    }

    private enum CodingKeys: String, CodingKey { case id, type, title, subtitle, state, timestampMs, peerName }
}

public struct SubscriptionSummary: Sendable, Equatable, Decodable {
    public var tier: AccountTier
    public var status: String
    public var currentPeriodEnd: Date?

    public init(tier: AccountTier = .free, status: String = "", currentPeriodEnd: Date? = nil) {
        self.tier = tier
        self.status = status
        self.currentPeriodEnd = currentPeriodEnd
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tier = c.lenient(.tier, AccountTier.free)
        status = c.lenient(.status, "")
        currentPeriodEnd = (c.lenient(.currentPeriodEnd) as FlexDate?)?.date
    }

    private enum CodingKeys: String, CodingKey { case tier, status, currentPeriodEnd }
}

/// `GetTenantDashboardSummary`.
public struct DashboardSummary: Sendable, Equatable, Decodable {
    public var peersTotal: Int
    public var peersOnline: Int
    public var bytesRx: Int64
    public var bytesTx: Int64
    public var uptime: FleetUptime?
    public var activity: [DashboardActivity]
    public var sshSessions24h: Int
    public var winboxSessions24h: Int
    public var portalLogins24h: Int
    public var subscription: SubscriptionSummary?
    public var generatedAt: Date?

    public init(peersTotal: Int = 0, peersOnline: Int = 0, bytesRx: Int64 = 0, bytesTx: Int64 = 0,
                uptime: FleetUptime? = nil, subscription: SubscriptionSummary? = nil) {
        self.peersTotal = peersTotal
        self.peersOnline = peersOnline
        self.bytesRx = bytesRx
        self.bytesTx = bytesTx
        self.uptime = uptime
        activity = []
        sshSessions24h = 0
        winboxSessions24h = 0
        portalLogins24h = 0
        self.subscription = subscription
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        peersTotal = c.lenient(.peersTotal, 0)
        peersOnline = c.lenient(.peersOnline, 0)
        bytesRx = c.lenient(.bytesRx, FlexInt64(0)).value
        bytesTx = c.lenient(.bytesTx, FlexInt64(0)).value
        uptime = c.lenient(.uptime)
        activity = c.lenient(.activity, [])
        sshSessions24h = c.lenient(.sshSessions24h, 0)
        winboxSessions24h = c.lenient(.winboxSessions24h, 0)
        portalLogins24h = c.lenient(.portalLogins24h, 0)
        subscription = c.lenient(.subscription)
        let ms = c.lenient(.generatedAtMs, FlexInt64(0)).value
        generatedAt = ms > 0 ? Date(timeIntervalSince1970: Double(ms) / 1000) : nil
    }

    private enum CodingKeys: String, CodingKey {
        case peersTotal, peersOnline, bytesRx, bytesTx, uptime, activity, subscription, generatedAtMs
        // convertFromSnakeCase capitalises "24h" to "24H".
        case sshSessions24h = "sshSessions24H", winboxSessions24h = "winboxSessions24H"
        case portalLogins24h = "portalLogins24H"
    }
}

// MARK: - Account and billing

/// `GetTenantAccount`.
public struct AccountInfo: Sendable, Equatable, Decodable {
    public var accountId: String
    public var tenantId: String
    public var fullName: String
    public var email: String
    public var tier: AccountTier
    public var twoFaMethod: String
    public var createdAt: Date?
    public var lastLogin: Date?
    public var peerCount: Int
    public var maxPeers: Int
    /// The caller's own account has no password (Auth0 sign-in only).
    public var passwordless: Bool
    /// The caller's own email: what deletion erases and must be typed.
    public var ownEmail: String
    /// The network's own name (`account.name`), e.g. the company.
    public var accountName: String = ""
    public var phone: String = ""
    public var company: String = ""
    /// ISO 639-1 ("en", "ar"); empty when unset.
    public var preferredLanguage: String = ""

    public init(accountId: String = "", tenantId: String = "", fullName: String = "", email: String = "",
                tier: AccountTier = .free, twoFaMethod: String = "", peerCount: Int = 0, maxPeers: Int = 0,
                passwordless: Bool = false, ownEmail: String = "") {
        self.accountId = accountId
        self.tenantId = tenantId
        self.fullName = fullName
        self.email = email
        self.tier = tier
        self.twoFaMethod = twoFaMethod
        self.peerCount = peerCount
        self.maxPeers = maxPeers
        self.passwordless = passwordless
        self.ownEmail = ownEmail
    }

    private struct Inner: Decodable {
        var id: String
        var name: String
        var tier: AccountTier
        var company: String
        var preferredLanguage: String
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.lenient(.id, "")
            name = c.lenient(.name, "")
            tier = c.lenient(.tier, AccountTier.free)
            company = c.lenient(.company, "")
            preferredLanguage = c.lenient(.preferredLanguage, "")
        }
        private enum CodingKeys: String, CodingKey { case id, name, tier, company, preferredLanguage }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let inner: Inner? = c.lenient(.account)
        accountId = inner?.id ?? ""
        tier = inner?.tier ?? .free
        tenantId = c.lenient(.tenantId, "")
        fullName = c.lenient(.fullName, "")
        email = c.lenient(.email, "")
        twoFaMethod = c.lenient(.twoFaMethod, "")
        createdAt = (c.lenient(.createdAt) as FlexDate?)?.date
        lastLogin = (c.lenient(.lastLogin) as FlexDate?)?.date
        peerCount = c.lenient(.peerCount, 0)
        maxPeers = c.lenient(.maxPeers, 0)
        passwordless = c.lenient(.passwordless, false)
        ownEmail = c.lenient(.ownEmail, "")
        accountName = inner?.name ?? ""
        phone = c.lenient(.phone, "")
        // As the web reads them: the account's own first, then the reply's.
        let company: String = c.lenient(.company, "")
        self.company = inner?.company.isEmpty == false ? inner!.company : company
        let language: String = c.lenient(.preferredLanguage, "")
        preferredLanguage = language.isEmpty ? (inner?.preferredLanguage ?? "") : language
    }

    private enum CodingKeys: String, CodingKey {
        case account, tenantId, fullName, email, twoFaMethod, createdAt, lastLogin, peerCount, maxPeers, passwordless, ownEmail
        case phone, company, preferredLanguage
    }

    /// The email deletion asks for: the caller's own, else the account's.
    public var deletionEmail: String { ownEmail.isEmpty ? email : ownEmail }
}

/// `TenantBillingService.GetSubscriptionStatus` (read only).
public struct SubscriptionStatus: Sendable, Equatable, Decodable {
    public var tier: AccountTier
    /// active, trialing, past_due, cancelled, paused, none
    public var status: String
    public var currentPeriodEnd: Date?
    public var cancelAtPeriodEnd: Bool
    public var trialEnd: Date?

    public init(tier: AccountTier = .free, status: String = "", currentPeriodEnd: Date? = nil,
                cancelAtPeriodEnd: Bool = false) {
        self.tier = tier
        self.status = status
        self.currentPeriodEnd = currentPeriodEnd
        self.cancelAtPeriodEnd = cancelAtPeriodEnd
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tier = c.lenient(.currentTier, AccountTier.free)
        status = c.lenient(.subscriptionStatus, "")
        currentPeriodEnd = (c.lenient(.currentPeriodEnd) as FlexDate?)?.date
        cancelAtPeriodEnd = c.lenient(.cancelAtPeriodEnd, false)
        trialEnd = (c.lenient(.trialEnd) as FlexDate?)?.date
    }

    private enum CodingKeys: String, CodingKey { case currentTier, subscriptionStatus, currentPeriodEnd, cancelAtPeriodEnd, trialEnd }
}

// MARK: - Writes and small replies

/// `{success, message}` replies.
public struct ActionReply: Sendable, Equatable, Decodable {
    public var success: Bool
    public var message: String

    public init(success: Bool, message: String = "") {
        self.success = success
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = c.lenient(.success, false)
        message = c.lenient(.message, "")
    }

    private enum CodingKeys: String, CodingKey { case success, message }
}

struct NotificationReply: Decodable {
    var success: Bool
    var message: String
    var notificationEnabled: Bool
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = c.lenient(.success, false)
        message = c.lenient(.message, "")
        notificationEnabled = c.lenient(.notificationEnabled, false)
    }
    private enum CodingKeys: String, CodingKey { case success, message, notificationEnabled }
}

/// One `PingTenantPeer` stream item: a single ping, or the summary.
public struct PingEvent: Sendable, Equatable, Decodable {
    public var isSummary: Bool
    public var sequence: Int
    public var rttMs: Double
    public var success: Bool
    public var error: String
    public var peerIp: String
    public var packetsSent: Int
    public var packetsReceived: Int
    public var packetLossPercent: Double
    public var minRttMs: Double
    public var avgRttMs: Double
    public var maxRttMs: Double

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isSummary = c.lenient(.isSummary, false)
        sequence = c.lenient(.sequence, 0)
        rttMs = c.lenient(.rttMs, 0.0)
        success = c.lenient(.success, false)
        error = c.lenient(.error, "")
        peerIp = c.lenient(.peerIp, "")
        packetsSent = c.lenient(.packetsSent, 0)
        packetsReceived = c.lenient(.packetsReceived, 0)
        packetLossPercent = c.lenient(.packetLossPercent, 0.0)
        minRttMs = c.lenient(.minRttMs, 0.0)
        avgRttMs = c.lenient(.avgRttMs, 0.0)
        maxRttMs = c.lenient(.maxRttMs, 0.0)
    }

    private enum CodingKeys: String, CodingKey {
        case isSummary, sequence, rttMs, success, error, peerIp, packetsSent, packetsReceived, packetLossPercent
        case minRttMs, avgRttMs, maxRttMs
    }
}

/// What a finished ping shows.
public struct PingSummary: Sendable, Equatable {
    public var sent: Int
    public var received: Int
    public var averageMs: Double
    public var lossPercent: Double

    public init(sent: Int, received: Int, averageMs: Double, lossPercent: Double) {
        self.sent = sent
        self.received = received
        self.averageMs = averageMs
        self.lossPercent = lossPercent
    }

    /// The summary item if the stream sent one, else one built from the
    /// single pings.
    public static func from(_ events: [PingEvent]) -> PingSummary {
        if let s = events.last(where: \.isSummary) {
            return PingSummary(sent: s.packetsSent, received: s.packetsReceived, averageMs: s.avgRttMs,
                               lossPercent: s.packetLossPercent)
        }
        let pings = events.filter { !$0.isSummary }
        let ok = pings.filter(\.success)
        let average = ok.isEmpty ? 0 : ok.map(\.rttMs).reduce(0, +) / Double(ok.count)
        let loss = pings.isEmpty ? 100 : Double(pings.count - ok.count) / Double(pings.count) * 100
        return PingSummary(sent: pings.count, received: ok.count, averageMs: average, lossPercent: loss)
    }
}

public struct Send2FACodeReply: Sendable, Equatable, Decodable {
    public var success: Bool
    public var message: String
    public var expiresInSeconds: Int

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = c.lenient(.success, false)
        message = c.lenient(.message, "")
        expiresInSeconds = c.lenient(.expiresInSeconds, 0)
    }

    private enum CodingKeys: String, CodingKey { case success, message, expiresInSeconds }
}

// MARK: - Password reset (public)

public struct PasswordResetStart: Sendable, Equatable, Decodable {
    public var success: Bool
    public var message: String
    public var resetToken: String
    public var phoneMasked: String
    public var rateLimited: Bool
    public var retryAfter: Int
    public var accountNotFound: Bool
    public var captchaRequired: Bool
    public var captchaChallenge: CaptchaProblem?

    public init(success: Bool = false, message: String = "", resetToken: String = "", phoneMasked: String = "") {
        self.success = success
        self.message = message
        self.resetToken = resetToken
        self.phoneMasked = phoneMasked
        rateLimited = false
        retryAfter = 0
        accountNotFound = false
        captchaRequired = false
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = c.lenient(.success, false)
        message = c.lenient(.message, "")
        resetToken = c.lenient(.resetToken, "")
        phoneMasked = c.lenient(.phoneMasked, "")
        rateLimited = c.lenient(.rateLimited, false)
        retryAfter = c.lenient(.retryAfter, 0)
        accountNotFound = c.lenient(.accountNotFound, false)
        captchaRequired = c.lenient(.captchaRequired, false)
        captchaChallenge = c.lenient(.captchaChallenge)
    }

    private enum CodingKeys: String, CodingKey {
        case success, message, resetToken, phoneMasked, rateLimited, retryAfter, accountNotFound, captchaRequired, captchaChallenge
    }
}

public struct PasswordResetStep: Sendable, Equatable, Decodable {
    public var success: Bool
    public var message: String
    /// `VerifyResetCode`'s token for `ResetPassword`.
    public var verifiedToken: String

    public init(success: Bool, message: String = "", verifiedToken: String = "") {
        self.success = success
        self.message = message
        self.verifiedToken = verifiedToken
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = c.lenient(.success, false)
        message = c.lenient(.message, "")
        verifiedToken = c.lenient(.verifiedToken, "")
    }

    private enum CodingKeys: String, CodingKey { case success, message, verifiedToken }
}
