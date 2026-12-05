import Foundation
import WantasticKit

// The console pages the Mac window shows natively beyond Overview and
// Devices: the Account page's security parts (profile, password, two-factor,
// sessions), Topology and Access control. Every call is one the web console
// makes with the same body (console/src/shared/store/account.ts,
// shared/apps/Topology.svelte, pages/Access.svelte), answered by the
// portal's tenant proxy (cmd/web/portal/pkg/wsgrpc/tenant_proxy.go).

// MARK: - Models

/// `GetTwoFASettings`.
public struct TwoFASettings: Sendable, Equatable, Decodable {
    public var enabled: Bool
    /// none, totp, email, device, sms, whatsapp
    public var currentMethod: String
    public var availableMethods: [String]

    public init(enabled: Bool = false, currentMethod: String = "none", availableMethods: [String] = []) {
        self.enabled = enabled
        self.currentMethod = currentMethod
        self.availableMethods = availableMethods
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.lenient(.enabled, false)
        let method: String = c.lenient(.currentMethod, "")
        currentMethod = method.isEmpty ? "none" : method
        availableMethods = c.lenient(.availableMethods, [])
    }

    private enum CodingKeys: String, CodingKey { case enabled, currentMethod, availableMethods }

    public var usesAuthenticatorApp: Bool { currentMethod == "totp" }
}

/// `SetupTOTP`: a new secret and its otpauth:// link (the app draws the QR
/// code from the link itself).
public struct TOTPSetup: Sendable, Equatable, Decodable {
    public var secret: String
    public var provisioningURL: String

    public init(secret: String, provisioningURL: String) {
        self.secret = secret
        self.provisioningURL = provisioningURL
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let a: String = c.lenient(.totpSecret, "")
        secret = a.isEmpty ? c.lenient(.secret, "") : a
        let b: String = c.lenient(.totpProvisioningUrl, "")
        provisioningURL = b.isEmpty ? c.lenient(.provisioningUrl, "") : b
    }

    private enum CodingKeys: String, CodingKey { case totpSecret, secret, totpProvisioningUrl, provisioningUrl }

    /// The secret in groups of four, for typing into an authenticator.
    public var groupedSecret: String {
        stride(from: 0, to: secret.count, by: 4).map { i -> String in
            let start = secret.index(secret.startIndex, offsetBy: i)
            let end = secret.index(start, offsetBy: min(4, secret.count - i))
            return String(secret[start..<end])
        }.joined(separator: " ")
    }
}

/// One signed-in console session (`ListTenantSessions`).
public struct TenantSession: Sendable, Equatable, Identifiable, Decodable {
    public var id: String
    public var ipAddress: String
    public var browser: String
    public var browserVersion: String
    public var os: String
    public var deviceType: String
    public var createdAt: Date?
    public var lastActivity: Date?
    public var isCurrent: Bool

    public init(id: String, ipAddress: String = "", browser: String = "", browserVersion: String = "", os: String = "",
                deviceType: String = "", createdAt: Date? = nil, lastActivity: Date? = nil, isCurrent: Bool = false) {
        self.id = id
        self.ipAddress = ipAddress
        self.browser = browser
        self.browserVersion = browserVersion
        self.os = os
        self.deviceType = deviceType
        self.createdAt = createdAt
        self.lastActivity = lastActivity
        self.isCurrent = isCurrent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.sessionId, "")
        ipAddress = c.lenient(.ipAddress, "")
        browser = c.lenient(.browser, "")
        browserVersion = c.lenient(.browserVersion, "")
        os = c.lenient(.os, "")
        deviceType = c.lenient(.deviceType, "")
        createdAt = (c.lenient(.createdAt) as FlexDate?)?.date
        lastActivity = (c.lenient(.lastActivity) as FlexDate?)?.date
        isCurrent = c.lenient(.isCurrent, false)
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, ipAddress, browser, browserVersion, os, deviceType, createdAt, lastActivity, isCurrent
    }

    /// "Safari on macOS"; nil when the server could not tell the browser or
    /// the system ("Unknown"), so the page can say "Unrecognised browser".
    public var clientName: String? {
        func known(_ s: String) -> String? {
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.isEmpty || t.caseInsensitiveCompare("unknown") == .orderedSame ? nil : t
        }
        switch (known(browser), known(os)) {
        case let (b?, o?): return "\(b) · \(o)"
        case let (b?, nil): return b
        case let (nil, o?): return o
        default: return nil
        }
    }

    /// The native apps name themselves in the user agent.
    public var isApp: Bool {
        browser.localizedCaseInsensitiveContains("wantastic") || deviceType.localizedCaseInsensitiveContains("native")
    }
}

struct TenantSessionList: Decodable {
    var sessions: [TenantSession]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessions = c.lenient(.sessions, [])
    }
    private enum CodingKeys: String, CodingKey { case sessions }
}

/// The network as the hub draws it (`GetTenantTopology`, mode virtual).
public struct TopologyGraph: Sendable, Equatable, Decodable {
    public var nodes: [TopologyNode]
    public var edges: [TopologyEdge]
    public var generatedAt: Date?

    public init(nodes: [TopologyNode] = [], edges: [TopologyEdge] = [], generatedAt: Date? = nil) {
        self.nodes = nodes
        self.edges = edges
        self.generatedAt = generatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nodes = c.lenient(.nodes, [])
        edges = c.lenient(.edges, [])
        generatedAt = (c.lenient(.generatedAt) as FlexDate?)?.date
    }

    private enum CodingKeys: String, CodingKey { case nodes, edges, generatedAt }

    /// The hub (tenant server) node, if drawn.
    public var hub: TopologyNode? { nodes.first { $0.kind == .server } }

    /// Devices and routers (known clients behind routers are counted apart).
    public var devices: [TopologyNode] { nodes.filter { $0.kind == .peer || $0.kind == .router } }

    public var knownClients: [TopologyNode] { nodes.filter { $0.kind == .knownClient } }

    /// Direct device-to-device links (the hub links are implied).
    public var directLinks: [TopologyEdge] { edges.filter { $0.kind == .peerToPeer } }
}

public struct TopologyNode: Sendable, Equatable, Identifiable, Decodable {
    public enum Kind: String, Sendable { case server, peer, router, knownClient, other }
    public enum Status: String, Sendable { case online, idle, offline, error, inactive, unknown }

    public var id: String
    public var label: String
    public var kind: Kind
    public var status: Status
    public var ip: String
    public var rxBytes: Int64
    public var txBytes: Int64
    public var hasSSH: Bool
    public var hasWinbox: Bool
    public var groups: [String]

    public init(id: String, label: String, kind: Kind = .peer, status: Status = .online, ip: String = "",
                rxBytes: Int64 = 0, txBytes: Int64 = 0, hasSSH: Bool = false, hasWinbox: Bool = false, groups: [String] = []) {
        self.id = id
        self.label = label
        self.kind = kind
        self.status = status
        self.ip = ip
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.hasSSH = hasSSH
        self.hasWinbox = hasWinbox
        self.groups = groups
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id, "")
        label = c.lenient(.label, "")
        kind = Self.kind(c.lenient(.type, FlexEnum("")).raw)
        status = Self.status(c.lenient(.status, FlexEnum("")).raw)
        ip = c.lenient(.ip, "")
        rxBytes = c.lenient(.rxBytes, FlexInt64(0)).value
        txBytes = c.lenient(.txBytes, FlexInt64(0)).value
        hasSSH = c.lenient(.hasSsh, false)
        hasWinbox = c.lenient(.hasWinbox, false)
        groups = c.lenient(.groups, [])
    }

    private enum CodingKeys: String, CodingKey { case id, label, type, status, ip, rxBytes, txBytes, hasSsh, hasWinbox, groups }

    static func kind(_ raw: String) -> Kind {
        switch raw {
        case "NODE_TYPE_SERVER", "1", "NODE_TYPE_GLOBAL_SERVER", "4": return .server
        case "NODE_TYPE_PEER", "2": return .peer
        case "NODE_TYPE_ROUTER", "3": return .router
        case "NODE_TYPE_KNOWN_CLIENT", "5": return .knownClient
        default: return .other
        }
    }

    static func status(_ raw: String) -> Status {
        switch raw {
        case "NODE_STATUS_ONLINE", "1": return .online
        case "NODE_STATUS_IDLE", "2": return .idle
        case "NODE_STATUS_OFFLINE", "3": return .offline
        case "NODE_STATUS_ERROR", "4": return .error
        case "NODE_STATUS_INACTIVE", "5": return .inactive
        default: return .unknown
        }
    }

    public var isUp: Bool { status == .online || status == .idle }
}

public struct TopologyEdge: Sendable, Equatable, Identifiable, Decodable {
    public enum Kind: String, Sendable { case peerToServer, peerToPeer, other }

    public var id: String
    public var source: String
    public var target: String
    public var kind: Kind
    public var active: Bool

    public init(id: String, source: String, target: String, kind: Kind = .peerToServer, active: Bool = true) {
        self.id = id
        self.source = source
        self.target = target
        self.kind = kind
        self.active = active
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = c.lenient(.source, "")
        target = c.lenient(.target, "")
        let raw: String = c.lenient(.id, "")
        id = raw.isEmpty ? source + ">" + target : raw
        switch c.lenient(.type, FlexEnum("")).raw {
        case "EDGE_TYPE_PEER_TO_SERVER", "1": kind = .peerToServer
        case "EDGE_TYPE_PEER_TO_PEER", "2": kind = .peerToPeer
        default: kind = .other
        }
        active = c.lenient(.active, false)
    }

    private enum CodingKeys: String, CodingKey { case id, source, target, type, active }
}

/// A protobuf enum as protojson writes it (name) or as a number.
struct FlexEnum: Decodable {
    var raw: String
    init(_ raw: String) { self.raw = raw }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            raw = s
        } else if let n = try? c.decode(Int.self) {
            raw = String(n)
        } else {
            raw = ""
        }
    }
}

/// `GetTenantACLSettings`: enforcement and what this viewer may change.
public struct ACLSettings: Sendable, Equatable, Decodable {
    public var enforce: Bool
    public var canEdit: Bool
    public var canChangeEnforcement: Bool
    public var fullNetwork: Bool
    public var overLimit: Bool
    /// The account whose devices the matrix covers (shared devices are
    /// left out).
    public var accountId: String = ""

    public init(enforce: Bool = false, canEdit: Bool = false, canChangeEnforcement: Bool = false, fullNetwork: Bool = true,
                overLimit: Bool = false) {
        self.enforce = enforce
        self.canEdit = canEdit
        self.canChangeEnforcement = canChangeEnforcement
        self.fullNetwork = fullNetwork
        self.overLimit = overLimit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enforce = c.lenient(.enforce, false)
        canEdit = c.lenient(.canEdit, false)
        canChangeEnforcement = c.lenient(.canChangeEnforcement, false)
        fullNetwork = c.lenient(.fullNetwork, true)
        overLimit = c.lenient(.overLimit, false)
        accountId = c.lenient(.accountId, "")
    }

    private enum CodingKeys: String, CodingKey { case enforce, canEdit, canChangeEnforcement, fullNetwork, overLimit, accountId }
}

/// A device group (`ListTenantPeerGroups`).
public struct PeerGroup: Sendable, Equatable, Identifiable, Decodable {
    public var id: String
    public var name: String
    public var displayName: String
    public var description: String
    public var peerIds: [String]

    public init(id: String, name: String, displayName: String = "", description: String = "", peerIds: [String] = []) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.description = description
        self.peerIds = peerIds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id, "")
        name = c.lenient(.name, "")
        displayName = c.lenient(.displayName, "")
        description = c.lenient(.description, "")
        peerIds = c.lenient(.peerIds, [])
    }

    private enum CodingKeys: String, CodingKey { case id, name, displayName, description, peerIds }

    public var title: String { displayName.isEmpty ? name : displayName }
}

/// An access rule (`ListTenantGroupLinks`, evaluation order, first match
/// wins). Source and destination are selector lists: "*" or
/// comma-separated `tag:`, `group:`, `peer:` and `client:` selectors.
public struct AccessRule: Sendable, Equatable, Identifiable, Decodable {
    public var id: String
    public var name: String
    public var description: String
    public var source: String
    public var destination: String
    /// allow or deny
    public var action: String
    public var protocols: [Int]
    public var ports: [String]
    public var enabled: Bool

    public init(id: String, name: String = "", description: String = "", source: String = "*", destination: String = "*",
                action: String = "allow", protocols: [Int] = [], ports: [String] = [], enabled: Bool = true) {
        self.id = id
        self.name = name
        self.description = description
        self.source = source
        self.destination = destination
        self.action = action
        self.protocols = protocols
        self.ports = ports
        self.enabled = enabled
    }

    private struct PortRange: Decodable {
        var start: Int
        var end: Int
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            start = c.lenient(.start, c.lenient(.startPort, 0))
            end = c.lenient(.end, c.lenient(.endPort, 0))
        }
        private enum CodingKeys: String, CodingKey { case start, end, startPort, endPort }
        var text: String { end > start ? "\(start)–\(end)" : "\(start)" }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(.id, "")
        name = c.lenient(.name, "")
        description = c.lenient(.description, "")
        source = c.lenient(.sourceGroupId, "*")
        destination = c.lenient(.destGroupId, "*")
        action = c.lenient(.action, "allow")
        protocols = c.lenient(.protocols, [])
        ports = (c.lenient(.portRanges, [PortRange]())).filter { $0.start > 0 }.map(\.text)
        // protojson omits false: a missing "enabled" on a rule that has an
        // id is a switched-off rule only when the field exists elsewhere;
        // the hub always writes it for rules created by Access control.
        enabled = c.lenient(.enabled, false)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, description, sourceGroupId, destGroupId, action, protocols, portRanges, enabled
    }

    public var allows: Bool { action.lowercased() != "deny" }

    /// Selectors as words: "*" is everyone; `group:<id>` takes the group's
    /// name; `peer:<id>` the device's.
    public static func describe(_ selector: String, groups: [PeerGroup], deviceName: (String) -> String?) -> [String] {
        selector.split(separator: ",").map { raw -> String in
            let s = raw.trimmingCharacters(in: .whitespaces)
            if s == "*" { return "*" }
            if s.hasPrefix("group:") {
                let id = String(s.dropFirst(6))
                return groups.first { $0.id == id || $0.name == id }?.title ?? id
            }
            if s.hasPrefix("peer:") {
                let id = String(s.dropFirst(5))
                return deviceName(id) ?? id
            }
            if s.hasPrefix("tag:") { return "#" + s.dropFirst(4) }
            if s.hasPrefix("client:") { return String(s.dropFirst(7)) }
            return groups.first { $0.id == s }?.title ?? s
        }
    }

    /// "TCP 22, 443" / "Any"; nil when every protocol and port is allowed.
    public var protocolText: String? {
        let names = protocols.map { p -> String in
            switch p {
            case 1: return "ICMP"
            case 6: return "TCP"
            case 17: return "UDP"
            default: return "IP \(p)"
            }
        }
        let parts = [names.joined(separator: "/"), ports.joined(separator: ", ")].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// `CheckTenantAccess`: would traffic from one device reach another.
public struct AccessCheck: Sendable, Equatable, Decodable {
    public var allowed: Bool
    /// carve_out | rule | default_allow | default_deny
    public var reason: String
    public var matchedRuleName: String

    public init(allowed: Bool, reason: String = "", matchedRuleName: String = "") {
        self.allowed = allowed
        self.reason = reason
        self.matchedRuleName = matchedRuleName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowed = c.lenient(.allowed, false)
        reason = c.lenient(.reason, "")
        matchedRuleName = c.lenient(.matchedRuleName, "")
    }

    private enum CodingKeys: String, CodingKey { case allowed, reason, matchedRuleName }
}

private struct GroupList: Decodable {
    var groups: [PeerGroup]
    init(from decoder: Decoder) throws {
        groups = (try decoder.container(keyedBy: CodingKeys.self)).lenient(.groups, [])
    }
    private enum CodingKeys: String, CodingKey { case groups }
}

private struct RuleList: Decodable {
    var links: [AccessRule]
    init(from decoder: Decoder) throws {
        links = (try decoder.container(keyedBy: CodingKeys.self)).lenient(.links, [])
    }
    private enum CodingKeys: String, CodingKey { case links }
}

// MARK: - API

/// The calls behind the native console pages.
public protocol ConsolePagesAPI: Sendable {
    func twoFactor() async throws -> TwoFASettings
    func setupTOTP() async throws -> TOTPSetup
    /// Turns the authenticator app on: the hub checks the code against the secret.
    func enableTOTP(secret: String, code: String) async throws
    /// "none" turns two-factor off; "email" sends codes by email.
    func setTwoFactor(method: String) async throws
    func updateProfile(fullName: String, phone: String) async throws
    func changePassword(current: String, new: String) async throws
    func sessions() async throws -> [TenantSession]
    func endSession(id: String) async throws
    func topology() async throws -> TopologyGraph
    func aclSettings() async throws -> ACLSettings
    func groups() async throws -> [PeerGroup]
    func rules() async throws -> [AccessRule]
    func setRule(id: String, enabled: Bool) async throws
    func checkAccess(from source: String, to destination: String, protocolNumber: Int, port: String) async throws -> AccessCheck
    /// The reach matrix for traffic (0 any, 1 ICMP, 6 TCP, 17 UDP; port for
    /// TCP and UDP only).
    func accessMatrix(protocolNumber: Int, port: Int) async throws -> AccessMatrix
    /// One cell of the matrix: may `source` reach `destination`.
    func setPairAccess(from source: String, to destination: String, allow: Bool, protocolNumber: Int,
                       port: Int) async throws -> PairAccessResult
    func updateProfile(fullName: String, phone: String, company: String, language: String) async throws
    func alertRecipients() async throws -> AlertRecipients
    func setAlertRecipients(_ emails: [String]) async throws -> AlertRecipients
    func enrollmentTokens(tenantID: String) async throws -> [EnrollmentToken]
    func createEnrollmentToken(tenantID: String, name: String, expiresInDays: Int, maxUses: Int) async throws -> EnrollmentToken
    func deleteEnrollmentToken(tenantID: String, id: String) async throws
    func passkeys() async throws -> [PasskeyInfo]
    func renamePasskey(id: String, name: String) async throws
    func deletePasskey(id: String) async throws
}

/// The live pages over any console call (`service, method, JSON body`).
public struct LiveConsolePagesAPI: ConsolePagesAPI {
    public typealias Call = @Sendable (_ service: String, _ method: String, _ json: Data) async throws -> Data
    static let portal = "TenantPortalService"
    private let call: Call

    public init(call: @escaping Call) {
        self.call = call
    }

    private func send(_ method: String, _ body: [String: Any]) async throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: body)
        return try await call(Self.portal, method, json)
    }

    /// `{success:false, message}` is a refusal with the server's reason.
    private func action(_ method: String, _ body: [String: Any]) async throws {
        let data = try await send(method, body)
        if let reply = try? JSONDecoder.console.decode(ActionReply.self, from: data),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["success"] != nil,
           !reply.success {
            throw ConsoleError.refused(reply.message.isEmpty ? "Request failed" : reply.message)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder.console.decode(T.self, from: data) } catch { throw ConsoleError.badReply }
    }

    public func twoFactor() async throws -> TwoFASettings {
        try decode(TwoFASettings.self, try await send("GetTwoFASettings", ["tenant_id": ""]))
    }

    public func setupTOTP() async throws -> TOTPSetup {
        let setup = try decode(TOTPSetup.self, try await send("SetupTOTP", ["tenant_id": ""]))
        guard !setup.secret.isEmpty else { throw ConsoleError.badReply }
        return setup
    }

    public func enableTOTP(secret: String, code: String) async throws {
        try await action("SetTwoFAMethod", ["method": "totp", "totp_code": code, "totp_secret": secret])
    }

    public func setTwoFactor(method: String) async throws {
        try await action("SetTwoFAMethod", ["method": method, "device_fingerprint": "", "session_id": ""])
    }

    public func updateProfile(fullName: String, phone: String) async throws {
        try await action("UpdateTenantProfile", ["tenant_id": "", "full_name": fullName, "phone": phone])
    }

    public func changePassword(current: String, new: String) async throws {
        try await action("ChangePassword", ["tenant_id": "", "current_password": current, "new_password": new])
    }

    public func sessions() async throws -> [TenantSession] {
        try decode(TenantSessionList.self, try await send("ListTenantSessions", [:])).sessions
    }

    public func endSession(id: String) async throws {
        try await action("DeleteTenantSession", ["session_id": id])
    }

    public func topology() async throws -> TopologyGraph {
        try decode(TopologyGraph.self, try await send("GetTenantTopology", ["tenant_id": "", "mode": "virtual"]))
    }

    public func aclSettings() async throws -> ACLSettings {
        try decode(ACLSettings.self, try await send("GetTenantACLSettings", ["tenant_id": ""]))
    }

    public func groups() async throws -> [PeerGroup] {
        try decode(GroupList.self, try await send("ListTenantPeerGroups", ["tenant_id": ""])).groups
    }

    public func rules() async throws -> [AccessRule] {
        try decode(RuleList.self, try await send("ListTenantGroupLinks", ["tenant_id": ""])).links
    }

    public func setRule(id: String, enabled: Bool) async throws {
        _ = try await send("SetTenantGroupLinkEnabled", ["tenant_id": "", "link_id": id, "enabled": enabled])
    }

    public func checkAccess(from source: String, to destination: String, protocolNumber: Int, port: String) async throws -> AccessCheck {
        try decode(AccessCheck.self, try await send("CheckTenantAccess", [
            "tenant_id": "", "source_peer_id": source, "dest_peer_id": destination,
            "protocol": protocolNumber, "dest_port": port,
        ]))
    }

    public func accessMatrix(protocolNumber: Int, port: Int) async throws -> AccessMatrix {
        try decode(AccessMatrix.self, try await send("GetTenantAccessMatrix", [
            "tenant_id": "", "protocol": protocolNumber, "port": port,
        ]))
    }

    public func setPairAccess(from source: String, to destination: String, allow: Bool, protocolNumber: Int,
                              port: Int) async throws -> PairAccessResult {
        try decode(PairAccessResult.self, try await send("SetTenantPairAccess", [
            "tenant_id": "", "source_peer_id": source, "dest_peer_id": destination, "allow": allow,
            "protocol": protocolNumber, "port": port,
        ]))
    }

    public func updateProfile(fullName: String, phone: String, company: String, language: String) async throws {
        var body: [String: Any] = ["tenant_id": "", "full_name": fullName, "phone": phone, "company": company]
        if !language.isEmpty { body["preferred_language"] = language }
        try await action("UpdateTenantProfile", body)
    }

    public func alertRecipients() async throws -> AlertRecipients {
        try decode(AlertReply.self, try await send("GetAlertRecipients", ["tenant_id": ""])).value
    }

    public func setAlertRecipients(_ emails: [String]) async throws -> AlertRecipients {
        try decode(AlertReply.self, try await send("SetAlertRecipients", ["tenant_id": "", "emails": emails])).value
    }

    public func enrollmentTokens(tenantID: String) async throws -> [EnrollmentToken] {
        try decode(TokenList.self, try await send("ListEnrollmentTokens", ["tenant_id": tenantID])).tokens
    }

    public func createEnrollmentToken(tenantID: String, name: String, expiresInDays: Int, maxUses: Int) async throws -> EnrollmentToken {
        let reply = try decode(TokenReply.self, try await send("CreateEnrollmentToken", [
            "tenant_id": tenantID, "name": name, "expires_in_days": expiresInDays, "max_uses": maxUses,
        ]))
        guard let token = reply.token else { throw ConsoleError.badReply }
        return token
    }

    public func deleteEnrollmentToken(tenantID: String, id: String) async throws {
        try await action("DeleteEnrollmentToken", ["tenant_id": tenantID, "token_id": id])
    }

    public func passkeys() async throws -> [PasskeyInfo] {
        try decode(PasskeyList.self, try await send("ListPasskeys", ["tenant_id": ""])).passkeys
    }

    public func renamePasskey(id: String, name: String) async throws {
        _ = try await send("RenamePasskey", ["tenant_id": "", "id": id, "name": name.trimmingCharacters(in: .whitespaces)])
    }

    public func deletePasskey(id: String) async throws {
        try await action("DeletePasskey", ["tenant_id": "", "id": id])
    }
}

// MARK: - Presentation helpers (pure, tested)

/// Recent activity folded for reading: repeats of the same action on the
/// same device become one row with a count and the latest time.
public struct ActivityGroup: Sendable, Equatable, Identifiable {
    public var id: String
    public var type: String
    public var title: String
    public var subtitle: String
    public var peerName: String
    public var count: Int
    public var latest: Date?
    public var active: Bool

    public init(id: String, type: String, title: String, subtitle: String, peerName: String, count: Int, latest: Date?,
                active: Bool) {
        self.id = id
        self.type = type
        self.title = title
        self.subtitle = subtitle
        self.peerName = peerName
        self.count = count
        self.latest = latest
        self.active = active
    }

    /// Groups by type + title + subtitle, newest first, keeping the order of
    /// first appearance.
    public static func group(_ items: [DashboardActivity]) -> [ActivityGroup] {
        var order: [String] = []
        var groups: [String: ActivityGroup] = [:]
        for item in items {
            let key = [item.type, item.title, item.subtitle].joined(separator: "\u{1f}")
            if var g = groups[key] {
                g.count += 1
                if let t = item.timestamp, (g.latest ?? .distantPast) < t { g.latest = t }
                g.active = g.active || item.state == "active"
                groups[key] = g
            } else {
                order.append(key)
                groups[key] = ActivityGroup(id: item.id.isEmpty ? key : item.id, type: item.type, title: item.title,
                                            subtitle: item.subtitle, peerName: item.peerName, count: 1,
                                            latest: item.timestamp, active: item.state == "active")
            }
        }
        return order.compactMap { groups[$0] }.sorted { ($0.latest ?? .distantPast) > ($1.latest ?? .distantPast) }
    }

    /// "Unknown · Unknown" subtitles (an unrecognised browser) read as nothing.
    public var meaningfulSubtitle: String? {
        let parts = subtitle.split(separator: "·").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.caseInsensitiveCompare("unknown") != .orderedSame }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The name the account switcher shows. The core names a new account
/// "Account 1", "Account 2"…; when that default is all it has and this Mac
/// is a device of the signed-in console account, the console's own name for
/// the account is the real one.
public enum AccountDisplayName {
    public static func isDefault(_ name: String) -> Bool {
        let t = name.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return true }
        guard t.hasPrefix("Account ") else { return false }
        return Int(t.dropFirst(8)) != nil
    }

    /// The hub's generated overlay name ("tenant-e2322aa9"): an ID, never a
    /// name to show.
    public static func isGenerated(_ name: String) -> Bool {
        let t = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard t.hasPrefix("tenant-") else { return false }
        let rest = t.dropFirst(7)
        return rest.count >= 6 && rest.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    /// A name worth showing: not empty, not "Account N", not "tenant-…".
    public static func isHuman(_ name: String) -> Bool { !isDefault(name) && !isGenerated(name) }

    /// The name of the VPN's account: the core's own when a person chose it,
    /// else the console account's name, its owner's name or email (when this
    /// Mac is in that account), else the core's "Account N". Never the
    /// tenant ID.
    public static func resolve(coreName: String?, console: AccountInfo?, thisMacInConsoleAccount: Bool) -> String? {
        if let coreName, isHuman(coreName) { return coreName.trimmingCharacters(in: .whitespaces) }
        if thisMacInConsoleAccount, let console, let name = consoleName(console) { return name }
        if let coreName, isDefault(coreName), !coreName.trimmingCharacters(in: .whitespaces).isEmpty { return coreName }
        return nil
    }

    /// The console account's display name: its own name unless generated,
    /// else the owner's full name, else the email.
    public static func consoleName(_ console: AccountInfo) -> String? {
        for candidate in [console.accountName, console.fullName, console.email, console.ownEmail]
        where !candidate.isEmpty && isHuman(candidate) {
            return candidate
        }
        return nil
    }
}

/// Devices that share their local network: their allowed IPs carry a
/// subnet beyond their own /32 (or /128).
public enum LocalSubnets {
    public static func of(_ peer: Peer) -> [String] {
        peer.allowedIps.filter { cidr in
            guard let slash = cidr.firstIndex(of: "/"), let bits = Int(cidr[cidr.index(after: slash)...]) else { return false }
            let v6 = cidr.contains(":")
            if v6 { return bits < 128 && bits > 0 }
            return bits < 32 && bits > 0
        }
    }
}
