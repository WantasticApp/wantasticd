import Foundation
import WantasticControl

// The pure halves of the remaining rows: local access, accounts, the notice
// line, the public IP lookup and the icon's shape. Ported from
// pkg/runner/tray_localaccess.go, tray_accounts.go, tray.go,
// tray_publicip.go and tray_view.go; the AppKit menu only applies them.

// MARK: Local access

/// The "Share this device's local network" switch.
public struct LocalAccessRow: Equatable, Sendable {
    public var title: String
    public var checked: Bool
    public var enabled: Bool
    public var tooltip: String
}

/// The switch for status. on is what the switch showed last; pending is the
/// running action's progress ("turning on…"), "" when none. While nothing
/// runs the switch follows the core's setting. The core runs inside the
/// tunnel extension, so with the tunnel down (tunnelRunning false) the switch
/// shows the last known setting but is disabled until the user connects.
public func deriveLocalAccess(_ st: StatusResponse?, on: Bool, pending: String, tunnelRunning: Bool = true,
                              _ s: TrayStrings = .current) -> LocalAccessRow {
    let usable = st.map { $0.running && $0.claim == nil } ?? false
    var checked = on
    if usable && pending.isEmpty, let st { checked = st.localAccess }
    var title = s("local.title")
    if !pending.isEmpty { title += " · " + pending }
    var tip = s("local.tooltip")
    if !usable { tip = st?.claim != nil ? s("exit.login.first") : s("exit.daemon.down") }
    if usable && !tunnelRunning {
        return LocalAccessRow(title: title, checked: checked, enabled: false, tooltip: s("exit.connect.first"))
    }
    return LocalAccessRow(title: title, checked: checked, enabled: usable, tooltip: tip)
}

// MARK: Accounts

/// How long the first click on an account's bin waits for the second one
/// that removes it.
let trayRemoveConfirm: TimeInterval = 5
/// How often the account list is re-read while the menu is closed (it is
/// read on every refresh while open).
let trayAccountsEvery: TimeInterval = 10

/// The bin at the right edge of a removable account row.
public enum TrashMode: Int, Sendable {
    case hidden
    case shown
    /// Clicked once: red, a second click removes.
    case armed
}

public struct AccountRow: Equatable, Sendable {
    public var id: String
    /// The claim link of a pending account: a click shows its QR again.
    public var claimURL: String
    public var title: String
    public var checked: Bool
    public var tooltip: String
    public var trash: TrashMode
}

/// The "Account" submenu.
public struct AccountMenuState: Equatable, Sendable {
    public var header: String
    /// "This device is in one account" shows while there is no other.
    public var singleShown: Bool
    /// One row per account; none while there is only one.
    public var rows: [AccountRow]
    /// The QR's link after this list: cleared once its account is claimed.
    public var claimURL: String
}

/// The submenu for list. pending holds each busy account's progress
/// ("switching…"); armed the accounts whose bin was clicked once; claimURL
/// the link the QR shows now.
public func deriveAccountMenu(_ list: [Account], pending: [String: String], armed: Set<String>,
                              claimURL: String, activeName: String? = nil,
                              _ s: TrayStrings = .current) -> AccountMenuState {
    var active = "—"
    var stillPending = false
    for a in list {
        // The app's display name for the active account (the console's
        // name, never "Account 1" or the hub's "tenant-…" ID) when it has one.
        if a.active { active = activeName.flatMap { $0.isEmpty ? nil : $0 } ?? a.name }
        if a.pending && a.claimURL == claimURL { stillPending = true }
    }
    // A long account name must not stretch the main menu.
    var m = AccountMenuState(header: s("account.header", clip(active, maxHeaderName)), singleShown: list.count <= 1,
                             rows: [], claimURL: stillPending ? claimURL : "")
    guard list.count > 1 else { return m }
    for a in list {
        var title = a.active ? active : a.name
        if let p = pending[a.id], !p.isEmpty {
            title += " · " + p
        } else if a.pending {
            title += " · " + s("account.waiting")
        } else if !a.address.isEmpty {
            title += " · " + a.address
        }
        if armed.contains(a.id) { title = s("account.confirm.bin", a.name) }
        let busy = !(pending[a.id] ?? "").isEmpty
        // The account in use cannot be removed: switch away first.
        let trash: TrashMode = a.active || busy ? .hidden : armed.contains(a.id) ? .armed : .shown
        m.rows.append(AccountRow(
            id: a.id, claimURL: a.claimURL, title: title, checked: a.active,
            tooltip: a.pending ? s("account.row.pending.tooltip") : s("account.row.switch.tooltip", a.name),
            trash: trash))
    }
    return m
}

// MARK: Notice

/// The result of the last action ("✓ Connected", "⚠ …"). The macOS menu
/// shows only errors, under the primary switch, for `ttl` after they happen.
public struct TrayNotice: Equatable, Sendable {
    public static let ttl: TimeInterval = 8
    /// Bounds the notice's width.
    public static let maxLength = 56

    public private(set) var text = ""
    public private(set) var at: Date?

    public init() {}

    public mutating func set(_ text: String, now: Date = Date()) {
        self.text = text
        at = now
    }

    /// Records an action's outcome: its error, else the core's notice, else
    /// okText.
    public mutating func report(okText: String, notice: String, error: String?, now: Date = Date()) {
        if let error {
            set("⚠ " + error, now: now)
        } else if !notice.isEmpty {
            set("ℹ " + notice, now: now)
        } else {
            set("✓ " + okText, now: now)
        }
    }

    /// The error to show under the switch, clipped to the row; "" when none
    /// is recent.
    public func errorText(now: Date = Date()) -> String {
        guard let at, now.timeIntervalSince(at) <= Self.ttl, text.hasPrefix("⚠ ") else { return "" }
        return clip(text, Self.maxLength)
    }
}

// MARK: Public IP

/// Where the address row's public IP comes from.
let trayPublicIPURL = "https://get.wantastic.app/cdn-cgi/trace"

/// What decides the egress address: a new tunnel session or a change of
/// exit node invalidates the last lookup.
public struct TrayEgressKey: Equatable, Sendable {
    var tunnelStarted: Int64 = 0
    var device = ""
    var exitIP = ""
    var exitSince: Int64 = 0

    public init(_ st: StatusResponse?) {
        guard let st else { return }
        device = st.pubKey
        tunnelStarted = st.tunnelStartedAt
        if let exit = st.exitNodeState?.using, exit.state == "active" {
            exitIP = exit.ip
            exitSince = exit.since
        }
    }
}

/// The public IPv4 address in a Cloudflare trace ("ip=203.0.113.7"), or nil
/// when it holds none (or only a private one).
public func readTrayPublicIP(_ trace: String) -> String? {
    for line in trace.split(whereSeparator: \.isNewline) {
        guard line.hasPrefix("ip=") else { continue }
        let ip = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
        return isPublicIPv4(ip) ? ip : nil
    }
    return nil
}

func isPublicIPv4(_ s: String) -> Bool {
    let parts = s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
    guard parts.count == 4, parts.allSatisfy({ $0 != nil && $0! >= 0 && $0! <= 255 }) else { return false }
    let o = parts.map { $0! }
    switch (o[0], o[1]) {
    case (0, _), (127, _), (10, _), (172, 16...31), (192, 168), (169, 254): return false
    case (224...255, _): return false
    default: return true
    }
}

// MARK: Icon

/// The menu-bar icon's colour per state, as RGB bytes.
public let trayStateColors: [TrayState: (r: UInt8, g: UInt8, b: UInt8)] = [
    .daemonDown: (0xEF, 0x44, 0x44), // red
    .disconnected: (0x9C, 0xA3, 0xAF), // grey
    .connected: (0x22, 0xC5, 0x5E), // green
    .exitActive: (0x3B, 0x82, 0xF6), // blue
    .notSignedIn: (0xF5, 0x9E, 0x0B), // amber
    .noInternet: (0xEA, 0x58, 0x0C), // orange: up, but no path to the hub
]

/// The Wantastic logo (console img/icon/logo.svg) in a 0..1 box, y down.
public let trayLogo: [(x: Double, y: Double)] = [
    (0.20, 0.20), (0.50, 0.10), (0.80, 0.20), (0.65, 0.45),
    (0.80, 0.70), (0.50, 0.90), (0.20, 0.70), (0.35, 0.45),
]

/// The even-odd rule test of (px, py) against poly.
public func insidePolygon(_ px: Double, _ py: Double, _ poly: [(x: Double, y: Double)]) -> Bool {
    var inside = false
    var j = poly.count - 1
    for i in poly.indices {
        let a = poly[i], b = poly[j]
        if (a.y > py) != (b.y > py) && px < (b.x - a.x) * (py - a.y) / (b.y - a.y) + a.x {
            inside.toggle()
        }
        j = i
    }
    return inside
}

// MARK: Root rows

/// The root menu's rows (separators included), in menu order.
public enum TrayRootRow: Int, CaseIterable, Sendable {
    case header
    case exitNode
    case statsSeparator
    case address
    case latency
    case traffic
    /// Signed out: the QR code with its title and subtitle.
    case signInCard
    case loginBrowser
    case controlsSeparator
    case exitOffer
    case localNetwork
    case account
    case peersSeparator
    case peers
    case ping
    case pingResult
    case moreSeparator
    case more
    case quit

    var isSeparator: Bool {
        self == .statsSeparator || self == .controlsSeparator || self == .peersSeparator || self == .moreSeparator
    }
}

/// Signed out: the device waits for its claim, so nothing needs a session.
public func traySignedOut(_ v: TrayView) -> Bool { v.state == .notSignedIn }

/// The primary card's connect switch shows only when there is something to
/// connect.
public func trayHeaderShowsToggle(_ v: TrayView) -> Bool { !traySignedOut(v) }

/// The root rows v shows, in menu order. Signed in (or with the service
/// down) every row but the sign-in pair shows; signed out only the header,
/// the sign-in card and its link, Account, More and Quit. Separators never
/// lead, trail or follow one another.
public func trayRootRows(_ v: TrayView) -> [TrayRootRow] {
    let wanted: [TrayRootRow]
    if traySignedOut(v) {
        var rows: [TrayRootRow] = [.header, .statsSeparator]
        if !v.loginURL.isEmpty { rows += [.signInCard, .loginBrowser] }
        rows += [.controlsSeparator, .account, .moreSeparator, .more, .quit]
        wanted = rows
    } else {
        wanted = TrayRootRow.allCases.filter { $0 != .signInCard && $0 != .loginBrowser }
    }
    var out: [TrayRootRow] = []
    for r in wanted {
        if r.isSeparator && (out.last?.isSeparator ?? true) { continue }
        out.append(r)
    }
    while out.last?.isSeparator == true { out.removeLast() }
    return out
}

// MARK: Diagnostics

/// What "Copy diagnostics" copies when the core cannot answer (the tunnel
/// is down, or the request failed): the app's own view, in the same JSON
/// shape's leading fields, so a support report is never empty.
public func trayDiagnosticsFallback(appVersion: String, tunnel: String, error: String, now: Date = Date()) -> String {
    let info = ProcessInfo.processInfo
    let object: [String: Any] = [
        "ok": false,
        "error": error,
        "generated_at": ISO8601DateFormatter().string(from: now),
        "source": "app",
        "app_version": appVersion,
        "tunnel": tunnel,
        "os": "macOS " + info.operatingSystemVersionString,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
        return "{}"
    }
    return String(decoding: data, as: UTF8.self)
}
