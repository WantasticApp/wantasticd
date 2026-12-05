import Foundation
import WantasticControl
import WantasticTray

// Home's network at a glance, its one attention card, the Peers filter and
// Home's search (ios/UI_REDESIGN.md sections 4.1.3, 4.1.4, 4.4 and 5.1).
// Pure and tested on macOS; the views only draw these.

/// One summary tile.
public struct HomeTile: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case direct, relayed, exit, devices
    }

    public var kind: Kind
    /// The top-trailing value: a count, "On"/"Off", or "—" without data.
    public var value: String
    public var label: String
    public var caption: String?
    /// The exit tile is tinted only while an exit node is in use.
    public var active: Bool

    /// VoiceOver: "Direct, 4" / "Exit node, Off, Not in use".
    public func accessibilityLabel(_ s: IOSStrings) -> String {
        let base = s("a11y.tile", ["label": label, "value": value])
        guard let caption, !caption.isEmpty else { return base }
        return base + ", " + caption
    }
}

/// The console's device counts, when the console is signed in and loaded.
public struct DeviceCounts: Equatable, Sendable {
    public var online: Int
    public var total: Int

    public init(online: Int, total: Int) {
        self.online = online
        self.total = total
    }
}

public struct HomeTiles: Equatable, Sendable {
    /// The dash shown when there is no data (never "0").
    public static let noData = "—"

    public var direct: HomeTile
    public var relayed: HomeTile
    public var exit: HomeTile
    public var devices: HomeTile

    public var all: [HomeTile] { [direct, relayed, exit, devices] }

    /// - Parameters:
    ///   - status: the core's status (nil before the first read).
    ///   - tunnelRunning: the VPN is up.
    ///   - consoleSignedIn: the console session is signed in.
    ///   - devices: the console's counts (nil while unknown).
    public static func derive(status st: StatusResponse?, tunnelRunning: Bool, consoleSignedIn: Bool,
                              devices: DeviceCounts?, strings s: IOSStrings) -> HomeTiles {
        let live = tunnelRunning && st != nil
        let peers = PeerFilter.peers(st?.peers ?? [])
        let badges = peers.map { PeerBadge.of($0) }
        let directCount = badges.filter { $0 == .direct }.count
        let relayedCount = badges.filter { PeerFilter.relayed.matches($0) }.count
        let trying = badges.filter { $0 == .connecting }.count

        let direct = HomeTile(kind: .direct, value: live ? "\(directCount)" : noData, label: s("home.tile.direct"),
                              caption: nil, active: live)
        let relayed = HomeTile(kind: .relayed, value: live ? "\(relayedCount)" : noData,
                               label: s("home.tile.relayed"),
                               caption: live && trying > 0 ? s("home.tile.relayedTrying", ["count": "\(trying)"]) : nil,
                               active: live)

        let using = tunnelRunning ? st?.exitNodeState?.using : nil
        let exitCaption: String
        if !tunnelRunning {
            exitCaption = s("home.tile.connectToChoose")
        } else if let using {
            exitCaption = firstNonEmpty(using.hostname, using.ip)
        } else {
            exitCaption = s("home.tile.exitNotInUse")
        }
        let exit = HomeTile(kind: .exit, value: using != nil ? s("home.tile.exitOn") : s("home.tile.exitOff"),
                            label: s("home.tile.exit"), caption: exitCaption, active: using != nil)

        let devicesTile: HomeTile
        if !consoleSignedIn {
            devicesTile = HomeTile(kind: .devices, value: noData, label: s("home.tile.devices"),
                                   caption: s("home.tile.signInToSee"), active: false)
        } else if let devices {
            devicesTile = HomeTile(kind: .devices, value: "\(devices.online)", label: s("home.tile.devices"),
                                   caption: s("home.tile.devicesOf", ["total": "\(devices.total)"]), active: true)
        } else {
            devicesTile = HomeTile(kind: .devices, value: noData, label: s("home.tile.devices"), caption: nil,
                                   active: true)
        }
        return HomeTiles(direct: direct, relayed: relayed, exit: exit, devices: devicesTile)
    }
}

/// The attention card's one item, highest priority first (section 4.1.4).
public enum HomeAttention: Equatable, Sendable {
    /// The VPN configuration is missing or was declined.
    case allowVPN
    /// The last op failed; `canRetry` when the app can run it again.
    case error(message: String, canRetry: Bool)
    case noInternet
    /// The exit node in use is offline or not replying.
    case exitDown(name: String)
    /// The console is signed out while the VPN is signed in.
    case consoleSignIn

    public var announces: Bool {
        switch self {
        case .allowVPN, .error, .exitDown: return true
        case .noInternet, .consoleSignIn: return false
        }
    }

    public static func pick(showsAllowBanner: Bool, configurationInvalid: Bool, errorMessage: String?,
                            canRetry: Bool, trayState: TrayState, exitDown: String?, consoleSignedOut: Bool,
                            consoleCardDismissed: Bool) -> HomeAttention? {
        if showsAllowBanner && configurationInvalid { return .allowVPN }
        if let errorMessage, !errorMessage.isEmpty { return .error(message: errorMessage, canRetry: canRetry) }
        if trayState == .noInternet { return .noInternet }
        if let exitDown { return .exitDown(name: exitDown) }
        if consoleSignedOut && !consoleCardDismissed { return .consoleSignIn }
        return nil
    }

    /// The exit node in use, by name, when it is offline, cannot be chosen
    /// any more, or did not answer its last ping; nil otherwise.
    public static func exitDown(status st: StatusResponse?, picker: ExitPickerState, pings: [String: PingResult],
                                tunnelRunning: Bool) -> String? {
        guard tunnelRunning, let using = st?.exitNodeState?.using, !using.ip.isEmpty else { return nil }
        let name = firstNonEmpty(using.hostname, using.ip)
        if let c = st?.exitNodeState?.candidates.first(where: { $0.ip == using.ip }), !c.online { return name }
        if let row = picker.rows.first(where: { $0.ip == using.ip }), row.checked, !row.enabled { return name }
        if let ping = pings[using.ip], ping.sent > 0, ping.received == 0 { return name }
        return nil
    }
}

/// The Peers filter (section 5.1): All, Direct, Relayed. Idle is a section,
/// not a filter. A peer still trying its direct path counts as relayed: its
/// traffic goes through the relay until the direct path is up.
public enum PeerFilter: String, Equatable, Sendable, CaseIterable, Identifiable {
    case all, direct, relayed

    public var id: String { rawValue }

    public var titleKey: String { "peers.filter." + rawValue }

    public func matches(_ badge: PeerBadge) -> Bool {
        switch self {
        case .all: return true
        case .direct: return badge == .direct
        case .relayed: return badge == .relay || badge == .relayTCP || badge == .connecting
        }
    }

    /// The peers the Peers tab lists (as `PeerList.sections`: tunnel peers
    /// only, keyed by public key, the first of each key).
    static func peers(_ all: [PeerInfo]) -> [PeerInfo] {
        var seen = Set<String>()
        return all.filter { $0.isP2P && !$0.publicKey.isEmpty && seen.insert($0.publicKey).inserted }
    }

    /// How many peers each filter shows.
    public static func counts(_ all: [PeerInfo], pings: [String: PingResult] = [:]) -> [PeerFilter: Int] {
        let badges = peers(all).map { PeerBadge.of($0, lastPing: pings[$0.assignedIP]) }
        var counts: [PeerFilter: Int] = [:]
        for filter in allCases { counts[filter] = badges.filter(filter.matches).count }
        return counts
    }

    /// The Peers list's sections, narrowed to this filter.
    public func sections(_ all: [PeerInfo], query: String = "", pings: [String: PingResult] = [:],
                         now: Date = Date()) -> [PeerSection] {
        PeerList.sections(all, query: query, now: now).compactMap { section in
            let kept = section.peers.filter { matches(PeerBadge.of($0, lastPing: pings[$0.assignedIP])) }
            return kept.isEmpty ? nil : PeerSection(kind: section.kind, peers: kept)
        }
    }

    /// "No direct peers right now" when this filter hides every peer.
    public var emptyKey: String? {
        switch self {
        case .all: return nil
        case .direct: return "peers.filterEmptyDirect"
        case .relayed: return "peers.filterEmptyRelayed"
        }
    }
}

/// Home's search over this tunnel's peers (the account's devices are
/// searched by the console's own store).
public enum HomeSearch {
    /// Matching peers, active first then idle, each by name; nothing for an
    /// empty query (recent searches are not kept).
    public static func peers(_ all: [PeerInfo], query: String, now: Date = Date()) -> [PeerInfo] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return PeerList.sections(all, query: query, now: now).flatMap(\.peers)
    }

    /// Home's Peers section: up to `limit` peers, the most recent handshake
    /// first.
    public static func recentPeers(_ all: [PeerInfo], limit: Int = 3) -> [PeerInfo] {
        let list = PeerFilter.peers(all).filter { $0.lastHandshake > 0 }
        return Array(list.sorted { a, b in
            a.lastHandshake == b.lastHandshake ? a.publicKey < b.publicKey : a.lastHandshake > b.lastHandshake
        }.prefix(limit))
    }
}
