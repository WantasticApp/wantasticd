import Foundation

// Replies of the core's request API (CONTRACT A.6). Each mirrors a Go type in
// internal/agent, internal/device or internal/accounts field for field, with
// the same snake_case JSON names. Go writes an empty slice as `null` and
// leaves `omitempty` fields out, so every field decodes as optional and falls
// back to its zero value, as Go's own decoder does.

/// A peer of the tunnel (device.PeerInfo).
public struct PeerInfo: Codable, Equatable, Sendable {
    public var publicKey: String
    /// VPN IP, e.g. "10.255.255.36".
    public var assignedIP: String
    public var hostname: String
    public var endpoint: String
    public var rxBytes: UInt64
    public var txBytes: UInt64
    public var isP2P: Bool
    /// "discovered" | "trying" | "established" | "failed" | "".
    public var p2pState: String
    public var lastHandshake: Int64

    enum CodingKeys: String, CodingKey {
        case publicKey = "public_key", assignedIP = "assigned_ip", hostname, endpoint
        case rxBytes = "rx_bytes", txBytes = "tx_bytes", isP2P = "is_p2p", p2pState = "p2p_state"
        case lastHandshake = "last_handshake"
    }

    public init(publicKey: String = "", assignedIP: String = "", hostname: String = "", endpoint: String = "",
                rxBytes: UInt64 = 0, txBytes: UInt64 = 0, isP2P: Bool = false, p2pState: String = "",
                lastHandshake: Int64 = 0) {
        self.publicKey = publicKey
        self.assignedIP = assignedIP
        self.hostname = hostname
        self.endpoint = endpoint
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.isP2P = isP2P
        self.p2pState = p2pState
        self.lastHandshake = lastHandshake
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(publicKey: try c.value(.publicKey, ""), assignedIP: try c.value(.assignedIP, ""),
                  hostname: try c.value(.hostname, ""), endpoint: try c.value(.endpoint, ""),
                  rxBytes: try c.value(.rxBytes, 0), txBytes: try c.value(.txBytes, 0),
                  isP2P: try c.value(.isP2P, false), p2pState: try c.value(.p2pState, ""),
                  lastHandshake: try c.value(.lastHandshake, 0))
    }
}

/// A peer using this device as its exit node (device.ExitUser).
public struct ExitUser: Codable, Equatable, Sendable {
    public var ip: String
    public var hostname: String
    public var lastSeen: Int64

    enum CodingKeys: String, CodingKey {
        case ip, hostname, lastSeen = "last_seen"
    }

    public init(ip: String = "", hostname: String = "", lastSeen: Int64 = 0) {
        self.ip = ip
        self.hostname = hostname
        self.lastSeen = lastSeen
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(ip: try c.value(.ip, ""), hostname: try c.value(.hostname, ""), lastSeen: try c.value(.lastSeen, 0))
    }
}

/// The exit node this device sends its traffic through (device.ExitUse).
public struct ExitUse: Codable, Equatable, Sendable {
    public var ip: String
    public var hostname: String
    public var publicKey: String
    /// "pending" | "active" | "standby".
    public var state: String
    /// "direct" | "relay" | "offline".
    public var path: String
    public var endpoint: String
    public var reason: String
    public var since: Int64

    enum CodingKeys: String, CodingKey {
        case ip, hostname, publicKey = "public_key", state, path, endpoint, reason, since
    }

    public init(ip: String = "", hostname: String = "", publicKey: String = "", state: String = "",
                path: String = "", endpoint: String = "", reason: String = "", since: Int64 = 0) {
        self.ip = ip
        self.hostname = hostname
        self.publicKey = publicKey
        self.state = state
        self.path = path
        self.endpoint = endpoint
        self.reason = reason
        self.since = since
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(ip: try c.value(.ip, ""), hostname: try c.value(.hostname, ""),
                  publicKey: try c.value(.publicKey, ""), state: try c.value(.state, ""),
                  path: try c.value(.path, ""), endpoint: try c.value(.endpoint, ""),
                  reason: try c.value(.reason, ""), since: try c.value(.since, 0))
    }
}

/// A peer that could serve as exit node (device.ExitCandidate).
public struct ExitCandidate: Codable, Equatable, Sendable {
    public var ip: String
    public var hostname: String
    public var publicKey: String
    /// "direct" | "relay".
    public var path: String
    /// "yes" | "no" | "unknown".
    public var offers: String
    public var online: Bool

    enum CodingKeys: String, CodingKey {
        case ip, hostname, publicKey = "public_key", path, offers, online
    }

    public init(ip: String = "", hostname: String = "", publicKey: String = "", path: String = "",
                offers: String = "", online: Bool = false) {
        self.ip = ip
        self.hostname = hostname
        self.publicKey = publicKey
        self.path = path
        self.offers = offers
        self.online = online
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(ip: try c.value(.ip, ""), hostname: try c.value(.hostname, ""),
                  publicKey: try c.value(.publicKey, ""), path: try c.value(.path, ""),
                  offers: try c.value(.offers, ""), online: try c.value(.online, false))
    }
}

/// Exit-node mode in both directions (device.ExitNodeStatus).
public struct ExitNodeStatus: Codable, Equatable, Sendable {
    // Exit side.
    public var supported: Bool
    public var unsupportedReason: String
    public var offering: Bool
    public var backend: String
    public var offerError: String
    public var users: [ExitUser]
    public var refused: UInt64
    // Client side.
    public var clientSupported: Bool
    /// Why `clientSupported` is false, when known.
    public var clientUnsupportedReason: String
    public var using: ExitUse?
    public var candidates: [ExitCandidate]

    enum CodingKeys: String, CodingKey {
        case supported, unsupportedReason = "unsupported_reason", offering, backend
        case offerError = "offer_error", users, refused = "refused_packets"
        case clientSupported = "client_supported", clientUnsupportedReason = "client_unsupported_reason"
        case using, candidates
    }

    public init(supported: Bool = false, unsupportedReason: String = "", offering: Bool = false,
                backend: String = "", offerError: String = "", users: [ExitUser] = [], refused: UInt64 = 0,
                clientSupported: Bool = false, clientUnsupportedReason: String = "", using: ExitUse? = nil,
                candidates: [ExitCandidate] = []) {
        self.supported = supported
        self.unsupportedReason = unsupportedReason
        self.offering = offering
        self.backend = backend
        self.offerError = offerError
        self.users = users
        self.refused = refused
        self.clientSupported = clientSupported
        self.clientUnsupportedReason = clientUnsupportedReason
        self.using = using
        self.candidates = candidates
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(supported: try c.value(.supported, false), unsupportedReason: try c.value(.unsupportedReason, ""),
                  offering: try c.value(.offering, false), backend: try c.value(.backend, ""),
                  offerError: try c.value(.offerError, ""), users: try c.value(.users, []),
                  refused: try c.value(.refused, 0), clientSupported: try c.value(.clientSupported, false),
                  clientUnsupportedReason: try c.value(.clientUnsupportedReason, ""),
                  using: try c.decodeIfPresent(ExitUse.self, forKey: .using),
                  candidates: try c.value(.candidates, []))
    }
}

/// The claim link of a device that is not signed in yet (agent.ClaimStatus).
public struct ClaimStatus: Codable, Equatable, Sendable {
    public var url: String
    public var publicKey: String

    enum CodingKeys: String, CodingKey {
        case url, publicKey = "public_key"
    }

    public init(url: String = "", publicKey: String = "") {
        self.url = url
        self.publicKey = publicKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(url: try c.value(.url, ""), publicKey: try c.value(.publicKey, ""))
    }
}

/// The `status` reply (agent.StatusResponse).
public struct StatusResponse: Codable, Equatable, Sendable {
    public var tunMode: Bool
    public var tunName: String
    public var running: Bool
    public var deviceRunning: Bool
    /// This device offers itself as exit node; `exitNodeState` has the detail.
    public var exitNode: Bool
    public var localAccess: Bool
    public var ips: [String]
    public var pubKey: String
    public var rxBytes: UInt64
    public var txBytes: UInt64
    public var peers: [PeerInfo]
    public var exitNodeState: ExitNodeStatus?
    public var version: String
    public var commit: String
    public var serverEndpoint: String
    /// The network's Wantastic router inside the tunnel; access rules never
    /// block it, so the tray measures latency to it.
    public var gateway: String
    public var tunnelStartedAt: Int64
    public var startedAt: Int64
    public var uptimeSec: Int64
    public var autoUpdate: Bool
    /// Set while the device waits to be added to an account.
    public var claim: ClaimStatus?
    /// Unix time of the last handshake with the hub (0 = none yet).
    public var hubLastHandshake: Int64
    /// Age of that handshake in seconds (-1 = none yet).
    public var hubHandshakeAgeSec: Int64
    /// False while the tunnel is up but the hub cannot be reached; nil from a
    /// core too old to say.
    public var hubReachable: Bool?

    enum CodingKeys: String, CodingKey {
        case tunMode = "tun_mode", tunName = "tun_name", running, deviceRunning = "device_running"
        case exitNode = "exit_node", localAccess = "local_access", ips, pubKey = "pubkey"
        case rxBytes = "rx_bytes", txBytes = "tx_bytes", peers, exitNodeState = "exit_node_state"
        case version, commit, serverEndpoint = "server_endpoint", gateway
        case tunnelStartedAt = "tunnel_started_at", startedAt = "started_at", uptimeSec = "uptime_sec"
        case autoUpdate = "auto_update", claim
        case hubLastHandshake = "hub_last_handshake", hubHandshakeAgeSec = "hub_handshake_age_sec"
        case hubReachable = "hub_reachable"
    }

    public init(tunMode: Bool = false, tunName: String = "", running: Bool = false, deviceRunning: Bool = false,
                exitNode: Bool = false, localAccess: Bool = false, ips: [String] = [], pubKey: String = "",
                rxBytes: UInt64 = 0, txBytes: UInt64 = 0, peers: [PeerInfo] = [],
                exitNodeState: ExitNodeStatus? = nil, version: String = "", commit: String = "",
                serverEndpoint: String = "", gateway: String = "", tunnelStartedAt: Int64 = 0,
                startedAt: Int64 = 0, uptimeSec: Int64 = 0, autoUpdate: Bool = false, claim: ClaimStatus? = nil,
                hubLastHandshake: Int64 = 0, hubHandshakeAgeSec: Int64 = 0, hubReachable: Bool? = nil) {
        self.tunMode = tunMode
        self.tunName = tunName
        self.running = running
        self.deviceRunning = deviceRunning
        self.exitNode = exitNode
        self.localAccess = localAccess
        self.ips = ips
        self.pubKey = pubKey
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.peers = peers
        self.exitNodeState = exitNodeState
        self.version = version
        self.commit = commit
        self.serverEndpoint = serverEndpoint
        self.gateway = gateway
        self.tunnelStartedAt = tunnelStartedAt
        self.startedAt = startedAt
        self.uptimeSec = uptimeSec
        self.autoUpdate = autoUpdate
        self.claim = claim
        self.hubLastHandshake = hubLastHandshake
        self.hubHandshakeAgeSec = hubHandshakeAgeSec
        self.hubReachable = hubReachable
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            tunMode: try c.value(.tunMode, false), tunName: try c.value(.tunName, ""),
            running: try c.value(.running, false), deviceRunning: try c.value(.deviceRunning, false),
            exitNode: try c.value(.exitNode, false), localAccess: try c.value(.localAccess, false),
            ips: try c.value(.ips, []), pubKey: try c.value(.pubKey, ""),
            rxBytes: try c.value(.rxBytes, 0), txBytes: try c.value(.txBytes, 0),
            peers: try c.value(.peers, []),
            exitNodeState: try c.decodeIfPresent(ExitNodeStatus.self, forKey: .exitNodeState),
            version: try c.value(.version, ""), commit: try c.value(.commit, ""),
            serverEndpoint: try c.value(.serverEndpoint, ""), gateway: try c.value(.gateway, ""),
            tunnelStartedAt: try c.value(.tunnelStartedAt, 0), startedAt: try c.value(.startedAt, 0),
            uptimeSec: try c.value(.uptimeSec, 0), autoUpdate: try c.value(.autoUpdate, false),
            claim: try c.decodeIfPresent(ClaimStatus.self, forKey: .claim),
            hubLastHandshake: try c.value(.hubLastHandshake, 0),
            hubHandshakeAgeSec: try c.value(.hubHandshakeAgeSec, 0),
            hubReachable: try c.decodeIfPresent(Bool.self, forKey: .hubReachable))
    }
}

/// The reply of the exit-node ops (agent.ExitNodeResponse).
public struct ExitNodeResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String
    public var notice: String
    public var state: ExitNodeStatus

    public init(ok: Bool = false, error: String = "", notice: String = "", state: ExitNodeStatus = .init()) {
        self.ok = ok
        self.error = error
        self.notice = notice
        self.state = state
    }

    enum CodingKeys: String, CodingKey {
        case ok, error, notice, state
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(ok: try c.value(.ok, false), error: try c.value(.error, ""), notice: try c.value(.notice, ""),
                  state: try c.value(.state, ExitNodeStatus()))
    }
}

/// Path classes of a peer, as status, peers and ping report them.
public enum PeerPath {
    public static let direct = "direct"
    public static let relay = "relay"
    public static let server = "server"
    public static let unknown = "unknown"

    /// How traffic to a peer travels (agent.PeerPath).
    public static func of(_ p: PeerInfo) -> String {
        if !p.isP2P { return server }
        if p.p2pState == "established" && !p.endpoint.isEmpty { return direct }
        return relay
    }
}

/// One target's summary in a ping reply (agent.PingResult).
public struct PingResult: Codable, Equatable, Sendable {
    public var target: String
    public var hostname: String
    public var ip: String
    public var publicKey: String
    public var path: String
    public var endpoint: String
    public var p2pState: String
    public var lastHandshake: Int64
    public var sent: Int
    public var received: Int
    public var lossPct: Double
    public var minMs: Double
    public var avgMs: Double
    public var maxMs: Double
    public var jitterMs: Double

    enum CodingKeys: String, CodingKey {
        case target, hostname, ip, publicKey = "public_key", path, endpoint, p2pState = "p2p_state"
        case lastHandshake = "last_handshake", sent, received, lossPct = "loss_pct"
        case minMs = "min_ms", avgMs = "avg_ms", maxMs = "max_ms", jitterMs = "jitter_ms"
    }

    public init(target: String = "", hostname: String = "", ip: String = "", publicKey: String = "",
                path: String = "", endpoint: String = "", p2pState: String = "", lastHandshake: Int64 = 0,
                sent: Int = 0, received: Int = 0, lossPct: Double = 0, minMs: Double = 0, avgMs: Double = 0,
                maxMs: Double = 0, jitterMs: Double = 0) {
        self.target = target
        self.hostname = hostname
        self.ip = ip
        self.publicKey = publicKey
        self.path = path
        self.endpoint = endpoint
        self.p2pState = p2pState
        self.lastHandshake = lastHandshake
        self.sent = sent
        self.received = received
        self.lossPct = lossPct
        self.minMs = minMs
        self.avgMs = avgMs
        self.maxMs = maxMs
        self.jitterMs = jitterMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(target: try c.value(.target, ""), hostname: try c.value(.hostname, ""), ip: try c.value(.ip, ""),
                  publicKey: try c.value(.publicKey, ""), path: try c.value(.path, ""),
                  endpoint: try c.value(.endpoint, ""), p2pState: try c.value(.p2pState, ""),
                  lastHandshake: try c.value(.lastHandshake, 0), sent: try c.value(.sent, 0),
                  received: try c.value(.received, 0), lossPct: try c.value(.lossPct, 0),
                  minMs: try c.value(.minMs, 0), avgMs: try c.value(.avgMs, 0), maxMs: try c.value(.maxMs, 0),
                  jitterMs: try c.value(.jitterMs, 0))
    }
}

/// The `ping` reply (agent.PingResponse): the results list sits under
/// `results`, beside the request envelope's `ok` and `error`.
public struct PingResponse: Codable, Equatable, Sendable {
    public var count: Int
    public var intervalMs: Int64
    public var timeoutMs: Int64
    public var results: [PingResult]
    public var error: String

    enum CodingKeys: String, CodingKey {
        case count, intervalMs = "interval_ms", timeoutMs = "timeout_ms", results, error
    }

    public init(count: Int = 0, intervalMs: Int64 = 0, timeoutMs: Int64 = 0, results: [PingResult] = [],
                error: String = "") {
        self.count = count
        self.intervalMs = intervalMs
        self.timeoutMs = timeoutMs
        self.results = results
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(count: try c.value(.count, 0), intervalMs: try c.value(.intervalMs, 0),
                  timeoutMs: try c.value(.timeoutMs, 0), results: try c.value(.results, []),
                  error: try c.value(.error, ""))
    }
}

/// An account on this device (accounts.Account).
public struct Account: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var active: Bool
    public var address: String
    /// Pending accounts wait to be claimed with `claimURL`.
    public var pending: Bool
    public var claimURL: String

    enum CodingKeys: String, CodingKey {
        case id, name, active, address, pending, claimURL = "claim_url"
    }

    public init(id: String = "", name: String = "", active: Bool = false, address: String = "",
                pending: Bool = false, claimURL: String = "") {
        self.id = id
        self.name = name
        self.active = active
        self.address = address
        self.pending = pending
        self.claimURL = claimURL
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.value(.id, ""), name: try c.value(.name, ""), active: try c.value(.active, false),
                  address: try c.value(.address, ""), pending: try c.value(.pending, false),
                  claimURL: try c.value(.claimURL, ""))
    }
}

/// The reply of the account ops (agent.AccountsResponse).
public struct AccountsResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String
    public var notice: String
    public var accounts: [Account]
    /// The account an add created, with the claim link to open.
    public var added: Account?

    enum CodingKeys: String, CodingKey {
        case ok, error, notice, accounts, added
    }

    public init(ok: Bool = false, error: String = "", notice: String = "", accounts: [Account] = [],
                added: Account? = nil) {
        self.ok = ok
        self.error = error
        self.notice = notice
        self.accounts = accounts
        self.added = added
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(ok: try c.value(.ok, false), error: try c.value(.error, ""), notice: try c.value(.notice, ""),
                  accounts: try c.value(.accounts, []), added: try c.decodeIfPresent(Account.self, forKey: .added))
    }
}

/// The envelope every reply carries: `{"ok": bool, "error": "...",
/// "notice": "..."}` beside the op's own result fields.
public struct ControlReply: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String
    public var notice: String

    enum CodingKeys: String, CodingKey {
        case ok, error, notice
    }

    public init(ok: Bool = false, error: String = "", notice: String = "") {
        self.ok = ok
        self.error = error
        self.notice = notice
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(ok: try c.value(.ok, false), error: try c.value(.error, ""), notice: try c.value(.notice, ""))
    }
}

extension KeyedDecodingContainer {
    /// The value under key, or `fallback` when the key is missing or `null`
    /// (Go's zero value for an `omitempty` field or a nil slice).
    func value<T: Decodable>(_ key: Key, _ fallback: T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback
    }
}

/// The extension's memory (`host.memory`): `phys_footprint` is what iOS
/// counts against the packet tunnel's limit; `available` is what is left
/// before it (iOS only, 0 elsewhere).
public struct HostMemory: Codable, Equatable, Sendable {
    public var ok: Bool
    public var physFootprint: UInt64
    public var available: UInt64

    enum CodingKeys: String, CodingKey {
        case ok, physFootprint = "phys_footprint", available
    }

    public init(ok: Bool = false, physFootprint: UInt64 = 0, available: UInt64 = 0) {
        self.ok = ok
        self.physFootprint = physFootprint
        self.available = available
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        physFootprint = (try? c.decode(UInt64.self, forKey: .physFootprint)) ?? 0
        available = (try? c.decode(UInt64.self, forKey: .available)) ?? 0
    }
}
