import Foundation
import WantasticControl

/// How traffic reaches a peer, as the Peers tab shows it (ios/APP_PLAN.md
/// section 4.2). Derived from the core's status; the last ping's `path`
/// tells a TCP relay apart until the core reports the path itself (F1).
public enum PeerBadge: Equatable, Sendable, CaseIterable {
    case direct
    case connecting
    case relay
    case relayTCP

    public static func of(_ peer: PeerInfo, lastPing: PingResult? = nil) -> PeerBadge {
        if peer.isP2P && peer.p2pState == "established" { return .direct }
        if peer.p2pState == "trying" { return .connecting }
        if lastPing?.path == "tcp" { return .relayTCP }
        return .relay
    }

    public var symbol: String {
        switch self {
        case .direct: return "arrow.left.arrow.right"
        case .connecting: return "arrow.triangle.2.circlepath"
        case .relay, .relayTCP: return "server.rack"
        }
    }

    public var titleKey: String {
        switch self {
        case .direct: return "peers.direct"
        case .connecting: return "peers.connecting"
        case .relay: return "peers.relay"
        case .relayTCP: return "peers.relayTCP"
        }
    }

    public var explanationKey: String { titleKey + "Explain" }
}

/// Active (a handshake in the last 3 minutes) or idle. Not online/offline:
/// WireGuard handshakes only when there is traffic.
public enum PeerSectionKind: String, Equatable, Sendable {
    case active
    case idle
}

public struct PeerSection: Equatable, Sendable, Identifiable {
    public var kind: PeerSectionKind
    public var peers: [PeerInfo]
    public var id: String { kind.rawValue }
}

public enum PeerList {
    /// A handshake younger than this makes a peer active.
    public static let activeWindow: TimeInterval = 180

    /// The tunnel's peers (the hub itself left out, as in the tray), filtered
    /// by query (name, VPN IP or endpoint, case-insensitive), in two
    /// sections sorted by name. Empty sections are dropped. Rows are keyed
    /// by public key, never by name or IP (two peers can share those).
    public static func sections(_ peers: [PeerInfo], query: String = "", now: Date = Date()) -> [PeerSection] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var seen = Set<String>()
        let list = peers.filter { p in
            guard p.isP2P, !p.publicKey.isEmpty, seen.insert(p.publicKey).inserted else { return false }
            if q.isEmpty { return true }
            return [p.hostname, p.assignedIP, p.endpoint].contains { $0.lowercased().contains(q) }
        }
        let sorted = list.sorted { a, b in
            let (na, nb) = (displayName(a).lowercased(), displayName(b).lowercased())
            return na == nb ? a.publicKey < b.publicKey : na < nb
        }
        let active = sorted.filter { isActive($0, now: now) }
        let idle = sorted.filter { !isActive($0, now: now) }
        return [PeerSection(kind: .active, peers: active), PeerSection(kind: .idle, peers: idle)]
            .filter { !$0.peers.isEmpty }
    }

    public static func isActive(_ p: PeerInfo, now: Date) -> Bool {
        guard p.lastHandshake > 0 else { return false }
        return now.timeIntervalSince1970 - TimeInterval(p.lastHandshake) <= activeWindow
    }

    /// The row's name: hostname, else VPN IP, else a short key.
    public static func displayName(_ p: PeerInfo) -> String {
        let host = p.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty { return host }
        if !p.assignedIP.isEmpty { return p.assignedIP }
        return p.publicKey.count > 10 ? String(p.publicKey.prefix(8)) + "…" : p.publicKey
    }

    /// The last handshake as the row shows it.
    public static func handshakeText(_ p: PeerInfo, now: Date = Date(), _ s: IOSStrings) -> String {
        guard p.lastHandshake > 0 else { return s("peers.never") }
        let date = Date(timeIntervalSince1970: TimeInterval(p.lastHandshake))
        return s("peers.handshake", ["time": s.relative(min(date, now), now: now)])
    }

    /// The last handshake's age alone ("26s ago"), for a row's second line.
    public static func handshakeAge(_ p: PeerInfo, now: Date = Date(), _ s: IOSStrings) -> String {
        guard p.lastHandshake > 0 else { return s("peers.never") }
        let date = Date(timeIntervalSince1970: TimeInterval(p.lastHandshake))
        return s.relative(min(date, now), now: now, narrow: true)
    }

    /// "12 ms" or "No reply" for a ping result.
    public static func pingText(_ r: PingResult?, _ s: IOSStrings) -> String? {
        guard let r, r.sent > 0 else { return nil }
        return r.received > 0 ? s.milliseconds(r.avgMs) : s("peers.noReply")
    }

    /// The detail screen's full ping line.
    public static func pingDetail(_ r: PingResult, _ s: IOSStrings) -> String {
        guard r.received > 0 else { return s("peers.noReply") }
        return s("peers.pingResult", [
            "min": s.milliseconds(r.minMs), "avg": s.milliseconds(r.avgMs), "max": s.milliseconds(r.maxMs),
            "loss": String(format: "%.0f", r.lossPct), "jitter": s.milliseconds(r.jitterMs),
        ])
    }

    /// "The ping went direct / through the relay / … over TCP."
    public static func pingPath(_ r: PingResult, _ s: IOSStrings) -> String? {
        let key: String
        switch r.path {
        case "direct": key = "peers.pathDirect"
        case "tcp": key = "peers.pathTCP"
        case "relay", "server": key = "peers.pathRelay"
        default: return nil
        }
        return s("peers.pingPath", ["path": s(key)])
    }

    /// The P2P state as words.
    public static func p2pText(_ p: PeerInfo, _ s: IOSStrings) -> String {
        switch p.p2pState {
        case "established": return s("peers.p2pEstablished")
        case "trying", "discovered": return s("peers.p2pTrying")
        default: return s("peers.p2pNone")
        }
    }
}
