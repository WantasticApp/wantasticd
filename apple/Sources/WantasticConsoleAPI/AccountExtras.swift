import Foundation
import WantasticKit

// Round 3: the web console's Access matrix ("Who can reach whom") and the
// Account page's notification recipients, onboarding keys and passkeys,
// over the same TenantPortalService RPCs (all on the portal's allow-list).

/// GetTenantAccessMatrix: rows are sources, columns destinations, in
/// `peerIDs` order; the diagonal means nothing.
public struct AccessMatrix: Sendable, Equatable, Decodable {
    public var peerIDs: [String]
    public var allowed: [[Bool]]
    public var truncated: Bool

    public init(peerIDs: [String], allowed: [[Bool]], truncated: Bool = false) {
        self.peerIDs = peerIDs
        self.allowed = allowed
        self.truncated = truncated
    }

    private struct Row: Decodable {
        var allowed: [Bool]
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            allowed = c.lenient(.allowed, [])
        }
        private enum CodingKeys: String, CodingKey { case allowed }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let ids: [String] = c.lenient(.peerIds, [])
        let rows: [Row] = c.lenient(.rows, [])
        peerIDs = ids
        allowed = ids.indices.map { i in
            ids.indices.map { j in i < rows.count && j < rows[i].allowed.count ? rows[i].allowed[j] : false }
        }
        truncated = c.lenient(.truncated, false)
    }

    private enum CodingKeys: String, CodingKey { case peerIds, rows, truncated }

    public var count: Int { peerIDs.count }

    public func allows(_ row: Int, _ col: Int) -> Bool {
        guard row != col, allowed.indices.contains(row), allowed[row].indices.contains(col) else { return false }
        return allowed[row][col]
    }

    /// Pairs that can connect and pairs that are blocked (the diagonal is
    /// neither).
    public var counts: (allowed: Int, blocked: Int) {
        var a = 0, b = 0
        for i in peerIDs.indices {
            for j in peerIDs.indices where i != j {
                if allows(i, j) { a += 1 } else { b += 1 }
            }
        }
        return (a, b)
    }

    /// This matrix with one cell changed (the optimistic update).
    public func setting(_ row: Int, _ col: Int, to value: Bool) -> AccessMatrix {
        guard row != col, allowed.indices.contains(row), allowed[row].indices.contains(col) else { return self }
        var copy = self
        copy.allowed[row][col] = value
        return copy
    }
}

/// The carve-out guard before blocking a pair: a device and its own
/// connection are never blocked. Fails closed: without the hub's answer
/// (nil: the check failed) the block is refused too.
public enum PairBlockGuard {
    public enum Verdict: Sendable, Equatable { case allowed, carveOut, unchecked }

    public static func verdict(_ check: AccessCheck?) -> Verdict {
        guard let check else { return .unchecked }
        return check.reason == "carve_out" ? .carveOut : .allowed
    }
}

/// SetTenantPairAccess: what the hub installed, and the matrix after it.
public struct PairAccessResult: Sendable, Equatable, Decodable {
    public var allowed: Bool
    /// The hub added a catch-all rule to make the change possible.
    public var addedCatchAll: Bool
    public var matrix: AccessMatrix?

    public init(allowed: Bool, addedCatchAll: Bool = false, matrix: AccessMatrix? = nil) {
        self.allowed = allowed
        self.addedCatchAll = addedCatchAll
        self.matrix = matrix
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowed = c.lenient(.allowed, false)
        addedCatchAll = c.lenient(.addedCatchAll, false)
        matrix = c.lenient(.matrix)
    }

    private enum CodingKeys: String, CodingKey { case allowed, addedCatchAll, matrix }
}

/// Extra recipients of device-offline alerts (the account email always gets
/// them).
public struct AlertRecipients: Sendable, Equatable, Decodable {
    public var emails: [String]
    public var maxRecipients: Int
    public var accountEmail: String
    public var canEdit: Bool

    public init(emails: [String] = [], maxRecipients: Int = 0, accountEmail: String = "", canEdit: Bool = false) {
        self.emails = emails
        self.maxRecipients = maxRecipients
        self.accountEmail = accountEmail
        self.canEdit = canEdit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        emails = c.lenient(.emails, [])
        maxRecipients = c.lenient(.maxRecipients, 0)
        accountEmail = c.lenient(.accountEmail, "")
        canEdit = c.lenient(.canEdit, false)
    }

    private enum CodingKeys: String, CodingKey { case emails, maxRecipients, accountEmail, canEdit }

    /// A plausible address, as the web checks it before saving.
    public static func isValidEmail(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let at = t.firstIndex(of: "@"), at > t.startIndex else { return false }
        let domain = t[t.index(after: at)...]
        return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".") && !t.contains(" ")
    }
}

/// An onboarding (enrolment) key: devices that present it join the account.
public struct EnrollmentToken: Sendable, Equatable, Identifiable, Decodable {
    public var id: String
    public var name: String
    public var token: String
    public var maxUses: Int
    public var usageCount: Int
    public var expiresAt: Date?
    public var createdAt: Date?
    public var createdBy: String

    public init(id: String, name: String, token: String = "", maxUses: Int = 0, usageCount: Int = 0,
                expiresAt: Date? = nil, createdAt: Date? = nil, createdBy: String = "") {
        self.id = id
        self.name = name
        self.token = token
        self.maxUses = maxUses
        self.usageCount = usageCount
        self.expiresAt = expiresAt
        self.createdAt = createdAt
        self.createdBy = createdBy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id, "")
        name = c.lenient(.name, "")
        token = c.lenient(.token, "")
        maxUses = c.lenient(.maxUses, 0)
        usageCount = c.lenient(.usageCount, 0)
        expiresAt = (c.lenient(.expiresAt) as FlexDate?)?.date
        createdAt = (c.lenient(.createdAt) as FlexDate?)?.date
        createdBy = c.lenient(.createdBy, "")
    }

    private enum CodingKeys: String, CodingKey { case id, name, token, maxUses, usageCount, expiresAt, createdAt, createdBy }

    public enum State: Sendable, Equatable { case active, expired, usedUp }

    public func state(now: Date = Date()) -> State {
        if let expiresAt, expiresAt <= now { return .expired }
        if maxUses > 0 && usageCount >= maxUses { return .usedUp }
        return .active
    }
}

/// A passkey second factor (WebAuthn credential) of the signed-in user.
public struct PasskeyInfo: Sendable, Equatable, Identifiable, Decodable {
    public var id: String
    public var name: String
    public var createdAt: Date?
    public var lastUsedAt: Date?
    public var synced: Bool

    public init(id: String, name: String, createdAt: Date? = nil, lastUsedAt: Date? = nil, synced: Bool = false) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.synced = synced
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id, "")
        name = c.lenient(.name, "")
        createdAt = (c.lenient(.createdAt) as FlexDate?)?.date
        let used = (c.lenient(.lastUsedAt) as FlexDate?)?.date
        lastUsedAt = used.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
        synced = c.lenient(.synced, false)
    }

    private enum CodingKeys: String, CodingKey { case id, name, createdAt, lastUsedAt, synced }
}

struct AlertReply: Decodable {
    var value: AlertRecipients
    init(from decoder: Decoder) throws { value = try AlertRecipients(from: decoder) }
}

struct TokenList: Decodable {
    var tokens: [EnrollmentToken]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tokens = c.lenient(.tokens, [])
    }
    private enum CodingKeys: String, CodingKey { case tokens }
}

struct TokenReply: Decodable {
    var token: EnrollmentToken?
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = c.lenient(.token)
    }
    private enum CodingKeys: String, CodingKey { case token }
}

struct PasskeyList: Decodable {
    var passkeys: [PasskeyInfo]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        passkeys = c.lenient(.passkeys, [])
    }
    private enum CodingKeys: String, CodingKey { case passkeys }
}
