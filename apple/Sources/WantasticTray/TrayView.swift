import Foundation
import WantasticControl

// What the top of the menu shows, derived from one status poll by pure
// functions so it is unit tested. Ported from pkg/runner/tray_view.go.

/// Drives the icon colour and the header line.
public enum TrayState: Int, CaseIterable, Sendable {
    case daemonDown
    case disconnected
    case connected
    case exitActive
    case notSignedIn
    /// The tunnel is up but the hub cannot be reached (its handshake is
    /// stale, or the gateway stopped answering): no internet on this
    /// machine, or the hub is down. WireGuard keeps retrying, so this
    /// recovers on its own.
    case noInternet
}

/// How many consecutive unanswered gateway probes downgrade a connected
/// tunnel, so one lost ICMP echo never flips the icon. A single reply
/// recovers it at once.
let gatewayMissesToDowngrade = 2

/// A state in which the tunnel is configured and running, whether or not
/// traffic flows right now: Disconnect is the toggle's action and the gateway
/// keeps being probed (so a downgrade can recover).
public func tunnelUp(_ s: TrayState) -> Bool {
    s == .connected || s == .exitActive || s == .noInternet
}

func stateOf(_ st: StatusResponse?, _ lat: GatewayLatency) -> TrayState {
    guard let st else { return .daemonDown }
    if st.claim != nil { return .notSignedIn }
    if !st.running || !st.deviceRunning { return .disconnected }
    if hubUnreachable(st, lat) { return .noInternet }
    if let u = st.exitNodeState?.using, u.state == "active" { return .exitActive }
    return .connected
}

/// True when the core reports the hub's handshake as stale or the gateway
/// missed `gatewayMissesToDowngrade` probes in a row. A core too old to
/// report HubReachable never downgrades on that fact.
func hubUnreachable(_ st: StatusResponse, _ lat: GatewayLatency) -> Bool {
    if st.hubReachable == false { return true }
    return lat.measured && !lat.replied && lat.misses >= gatewayMissesToDowngrade
}

/// The last round trip to the network's Wantastic gateway, measured while
/// the menu is open.
public struct GatewayLatency: Equatable, Sendable {
    /// A ping has completed.
    public var measured = false
    /// And the gateway answered.
    public var replied = false
    /// Average round trip when it did.
    public var ms: Double = 0
    /// Consecutive unanswered probes (0 after a reply).
    public var misses = 0

    public init(measured: Bool = false, replied: Bool = false, ms: Double = 0, misses: Int = 0) {
        self.measured = measured
        self.replied = replied
        self.ms = ms
        self.misses = misses
    }
}

/// The Latency row for a connected tunnel.
func latencyText(_ l: GatewayLatency, _ s: TrayStrings) -> String {
    if !l.measured { return s("latency.empty") }
    if !l.replied { return s("latency.row", s("latency.noreply")) }
    return s("latency.row", s("latency.ms", l.ms))
}

/// Everything the top of the menu shows.
public struct TrayView: Equatable, Sendable {
    public var state: TrayState
    public var tooltip = ""
    public var header = ""
    public var address = ""
    public var traffic = ""
    public var latency = ""
    public var details = ""
    public var toggleTitle = ""
    public var toggleEnabled = false
    public var peersTitle = ""
    /// The claim link Log in opens; empty once signed in.
    public var loginURL = ""
}

/// The colour of the status line under the primary switch.
public enum TrayTone: Int, Sendable {
    case neutral
    case progress
    case connected
    case disconnected
}

/// The compact status below the primary control switch. A running action
/// takes precedence over the last polled state.
public func trayHeroStatus(_ v: TrayView, _ st: StatusResponse?, tunnelAction: String, exitTarget: String,
                           exitIP: String, _ s: TrayStrings = .current) -> (String, TrayTone) {
    let using = st?.exitNodeState?.using
    if !exitTarget.isEmpty {
        if let u = using, u.ip == exitIP, u.state == "active", v.state == .exitActive {
            return (s("hero.exit.connected", clip(exitTarget, maxHeaderName)), .connected)
        }
        return (s("hero.exit.connecting", clip(exitTarget, maxHeaderName)), .progress)
    }
    if !tunnelAction.isEmpty { return (tunnelAction, .progress) }
    if let u = using {
        let name = clip(firstNonEmpty(u.hostname, u.ip), maxHeaderName)
        if u.state == "active" && v.state == .exitActive { return (s("hero.exit.connected", name), .connected) }
        if u.state == "pending" || u.state == "standby" { return (s("hero.exit.connecting", name), .progress) }
    }
    let status = String(v.header.drop(while: { "●○ ".contains($0) }))
    switch v.state {
    case .connected, .exitActive: return (status, .connected)
    case .disconnected, .daemonDown: return (status, .disconnected)
    case .noInternet: return (status, .progress)
    case .notSignedIn: return (status, .neutral)
    }
}

/// The text of "details.start" while the tunnel's configuration is missing:
/// the packet tunnel is started from the menu (or System Settings › VPN),
/// not by a service manager.
let tunnelStartHint = "System Settings › VPN › Wantastic"

public func deriveTrayView(_ st: StatusResponse?, _ lat: GatewayLatency, _ s: TrayStrings = .current) -> TrayView {
    var v = TrayView(state: stateOf(st, lat), toggleTitle: s("toggle.connect"))
    guard let st else {
        v.header = s("header.daemon.down")
        v.tooltip = s("tooltip.daemon.down")
        v.details = s("details.start", tunnelStartHint)
        (v.address, v.traffic, v.latency) = (s("addr.empty"), s("traffic.empty"), s("latency.empty"))
        v.peersTitle = s("peers.empty")
        return v
    }
    switch v.state {
    case .daemonDown:
        break
    case .notSignedIn:
        v.header = s("header.notsignedin")
        v.tooltip = s("tooltip.notsignedin")
        v.details = s("details.login")
        (v.address, v.traffic, v.latency) = (s("addr.empty"), s("traffic.empty"), s("latency.empty"))
        v.peersTitle = s("peers.empty")
        v.loginURL = st.claim?.url ?? ""
        return v
    case .disconnected:
        v.header = s("header.disconnected")
        v.tooltip = s("tooltip.disconnected")
        v.toggleEnabled = st.running
    case .noInternet:
        v.header = s("header.nointernet")
        if st.hubReachable == false && st.hubLastHandshake == 0 {
            // Just connected: the first handshake is still on its way.
            v.header = s("header.connecting")
        }
        v.tooltip = s("tooltip.nointernet")
        (v.toggleTitle, v.toggleEnabled) = (s("toggle.disconnect"), true)
    case .exitActive:
        let u = st.exitNodeState?.using
        let name = clip(firstNonEmpty(u?.hostname ?? "", u?.ip ?? ""), maxHeaderName)
        v.header = s("header.exit", name)
        v.tooltip = s("tooltip.exit", name)
        (v.toggleTitle, v.toggleEnabled) = (s("toggle.disconnect"), true)
    case .connected:
        v.header = s("header.connected")
        v.tooltip = s("tooltip.connected")
        (v.toggleTitle, v.toggleEnabled) = (s("toggle.disconnect"), true)
    }

    v.address = s("addr.empty")
    v.traffic = s("traffic", trayBytes(st.rxBytes), trayBytes(st.txBytes))
    v.latency = tunnelUp(v.state) ? latencyText(lat, s) : s("latency.empty")

    // Offline, the details row says for how long the hub has been silent in
    // place of the uptime (the row is sized for either).
    var details: [String] = []
    let hubSilent = v.state == .noInternet && st.hubReachable == false
    if hubSilent && st.hubLastHandshake > 0 {
        details.append(s("details.handshake.ago", trayDuration(TimeInterval(st.hubHandshakeAgeSec))))
    } else if hubSilent {
        details.append(s("details.handshake.never"))
    } else if st.uptimeSec > 0 {
        details.append(s("details.up", trayDuration(TimeInterval(st.uptimeSec))))
    }
    if !st.serverEndpoint.isEmpty { details.append(s("details.server", st.serverEndpoint)) }
    v.details = details.joined(separator: " · ")

    var direct = 0, relay = 0
    for p in st.peers {
        switch PeerPath.of(p) {
        case PeerPath.direct: direct += 1
        case PeerPath.server: break
        default: relay += 1
        }
    }
    v.peersTitle = s("peers", direct, relay)
    return v
}

/// A space the width of a digit in the system menu font (SF Pro). Padding a
/// number with it keeps columns aligned as the digits change, which an
/// ordinary space (about half a digit) cannot.
let figureSpace: Character = "\u{2007}"
/// Right-aligns the number so the decimal point and the unit after it hold
/// their place as the value ticks. 5 covers "999.9".
let mantissaWidth = 5
/// Bounds the exit-node name in the header so a long hostname can't stretch
/// the menu width.
let maxHeaderName = 24

/// Formats byte counters in decimal units with the app's unit spelling
/// ("kB", as ByteText in the main window), padded so the menu's columns hold.
public func trayBytes(_ n: UInt64) -> String {
    let unit = 1000.0
    if n < 1000 { return padLeft(String(n), mantissaWidth) + " B" }
    var value = Double(n) / unit
    let suffixes = ["kB", "MB", "GB", "TB", "PB", "EB"]
    var i = 0
    while value >= 999.95 && i < suffixes.count - 1 {
        value /= unit
        i += 1
    }
    return padLeft(String(format: "%.1f", value), mantissaWidth) + " " + suffixes[i]
}

/// Appends how long the current tunnel session has run (rather than the
/// core's uptime).
public func trayConnectionTime(_ status: String, _ st: StatusResponse?, now: Date) -> String {
    guard let st, st.tunnelStartedAt > 0 else { return status }
    let elapsed = now.timeIntervalSince(Date(timeIntervalSince1970: TimeInterval(st.tunnelStartedAt)))
    if elapsed < 0 { return status }
    return status + "  (" + trayDuration(elapsed) + ")"
}

/// Right-aligns s in a field of w figure spaces; longer is returned unchanged.
func padLeft(_ s: String, _ w: Int) -> String {
    let n = w - s.count
    return n > 0 ? String(repeating: figureSpace, count: n) + s : s
}

/// Shortens s to at most max characters, ending in an ellipsis when cut.
public func clip(_ s: String, _ max: Int) -> String {
    s.count <= max ? s : String(s.prefix(max - 1)) + "…"
}

public func trayDuration(_ seconds: TimeInterval) -> String {
    let d = Int(seconds.rounded())
    switch d {
    case ..<60: return "\(d)s"
    case ..<3600: return String(format: "%ldm%02lds", d / 60, d % 60)
    case ..<86400: return String(format: "%ldh%02ldm", d / 3600, (d / 60) % 60)
    default: return String(format: "%ldd%02ldh", d / 86400, (d / 3600) % 24)
    }
}

/// The first value that is not empty after trimming, trimmed.
public func firstNonEmpty(_ values: String...) -> String {
    for v in values {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
    }
    return ""
}

/// The "Ping all peers" result line; error is the request's failure.
public func pingSummary(_ pr: PingResponse?, error: String? = nil, _ s: TrayStrings = .current) -> String {
    if let error { return s("ping.failed", error) }
    guard let pr else { return s("ping.nopeers") }
    if !pr.error.isEmpty { return s("ping.failed", pr.error) }
    if pr.results.isEmpty { return s("ping.nopeers") }
    var up = 0
    var sum = 0.0
    for r in pr.results where r.received > 0 {
        up += 1
        sum += r.avgMs
    }
    if up == 0 { return s("ping.none", pr.results.count) }
    return s("ping.summary", up, pr.results.count, sum / Double(up))
}

/// One row under Peers; its submenu shows detail and copies vpnIP or
/// publicIP. tooltip never carries live values: a tooltip whose text changes
/// every refresh flickers while the pointer rests on it.
public struct PeerMenuEntry: Equatable, Sendable {
    public var title: String
    public var tooltip: String
    public var detail: String
    public var vpnIP: String
    public var publicIP: String
    /// Keys the device's quick actions (Screen Share, Remote Desktop, SSH).
    public var publicKey: String = ""
    public var name: String = ""
}

/// Every peer except the server, direct ones first, with the latency of the
/// last "Ping all peers" when there is one.
public func buildPeerMenuEntries(_ peers: [PeerInfo], latency: [String: PingResult], now: Date,
                                 _ s: TrayStrings = .current) -> [PeerMenuEntry] {
    var list = peers.filter(\.isP2P)
    // Stable: direct peers first, each group in the core's order.
    list = list.filter { PeerPath.of($0) == PeerPath.direct } + list.filter { PeerPath.of($0) != PeerPath.direct }
    return list.map { p in
        let path = PeerPath.of(p)
        let mark = path == PeerPath.direct ? "●" : "◌"
        var title = "\(mark) \(peerLabel(p)) · \(path)"
        if let r = latency[p.assignedIP] {
            title += " · " + (r.received > 0 ? s("latency.ms", r.avgMs) : s("latency.noreply"))
        }
        var handshake = s("handshake.never")
        if p.lastHandshake > 0 {
            let age = now.timeIntervalSince(Date(timeIntervalSince1970: TimeInterval(p.lastHandshake)))
            handshake = s("handshake.ago", trayDuration(age))
        }
        return PeerMenuEntry(
            title: "( " + title + " )",
            tooltip: s("peer.tooltip"),
            detail: "\(handshake) · ↓ \(trayBytes(p.rxBytes)) ↑ \(trayBytes(p.txBytes))",
            vpnIP: p.assignedIP.trimmingCharacters(in: .whitespaces),
            publicIP: endpointHost(p.endpoint),
            publicKey: p.publicKey,
            name: peerLabel(p))
    }
}

/// A peer row's name: its hostname, else its VPN IP, else its key.
func peerLabel(_ p: PeerInfo) -> String {
    firstNonEmpty(p.hostname, p.assignedIP, abbreviatePeerKey(p.publicKey))
}

/// The IP of a WireGuard "ip:port" (or "[ip6]:port") endpoint.
public func endpointHost(_ endpoint: String) -> String {
    let e = endpoint.trimmingCharacters(in: .whitespaces)
    if e.hasPrefix("["), let close = e.firstIndex(of: "]") {
        var host = String(e[e.index(after: e.startIndex)..<close])
        if let zone = host.firstIndex(of: "%") { host = String(host[..<zone]) }
        if host.lowercased().hasPrefix("::ffff:"), isIPv4(String(host.dropFirst(7))) { return String(host.dropFirst(7)) }
        return host
    }
    if let colon = e.lastIndex(of: ":"), e.firstIndex(of: ":") == colon {
        let host = String(e[..<colon])
        if isIPv4(host), Int(e[e.index(after: colon)...]) != nil { return host }
    }
    return e
}

private func isIPv4(_ s: String) -> Bool {
    let parts = s.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts.allSatisfy { p in
        !p.isEmpty && p.count <= 3 && p.allSatisfy(\.isASCII) && Int(p).map { $0 <= 255 } == true
    }
}

func abbreviatePeerKey(_ key: String) -> String {
    key.count <= 12 ? key : String(key.prefix(8)) + "…"
}

/// One quick action in a device's tray submenu.
public struct TrayQuickAction {
    public var title: String
    public var symbol: String
    public var enabled: Bool
    /// Why it is disabled, or what it does.
    public var help: String
    public var perform: () -> Void

    public init(title: String, symbol: String, enabled: Bool = true, help: String = "", perform: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.enabled = enabled
        self.help = help
        self.perform = perform
    }
}
