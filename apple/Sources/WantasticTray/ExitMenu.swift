import Foundation
import WantasticControl

// The exit-node rows (the sharing switch and the "Exit node" submenu),
// derived from status by pure functions so they are unit tested. Ported from
// pkg/runner/tray_exit_menu.go.

/// Bounds the "Use exit node" submenu.
let maxExitMenuItems = 20

public struct ExitMenuItem: Equatable, Sendable {
    public var ip = ""
    public var name = ""
    public var title = ""
    public var tooltip = ""
    public var checked = false
    public var enabled = false
}

/// Everything the tray shows for exit-node mode.
public struct ExitMenuState: Equatable, Sendable {
    public var header = ""
    public var offerTitle = ""
    public var offerTooltip = ""
    public var offerChecked = false
    public var offerEnabled = false
    public var useEnabled = false
    public var useTooltip = ""
    public var noneChecked = false
    public var noneEnabled = false
    public var items: [ExitMenuItem] = []
}

/// The exit-node rows for status. The core runs inside the tunnel extension,
/// so with the tunnel down (tunnelRunning false) the rows show the last known
/// settings but are disabled until the user connects.
public func deriveExitMenu(_ st: StatusResponse?, tunnelRunning: Bool = true,
                           _ s: TrayStrings = .current) -> ExitMenuState {
    var m = exitMenuState(st, s)
    guard !tunnelRunning, let st, st.running, st.claim == nil else { return m }
    (m.offerEnabled, m.useEnabled, m.noneEnabled) = (false, false, false)
    m.offerTooltip = s("exit.connect.first")
    m.useTooltip = m.offerTooltip
    for i in m.items.indices { m.items[i].enabled = false }
    return m
}

private func exitMenuState(_ st: StatusResponse?, _ s: TrayStrings) -> ExitMenuState {
    var m = ExitMenuState(header: s("exit.unavailable"), offerTitle: s("exit.offer.title"),
                          offerTooltip: s("exit.offer.tooltip"), noneChecked: true)
    if let st, st.claim != nil {
        m.offerTooltip = s("exit.login.first")
        m.useTooltip = s("exit.login.first")
        return m
    }
    guard let st, st.running else {
        m.offerTooltip = s("exit.daemon.down")
        m.useTooltip = s("exit.daemon.down")
        return m
    }
    guard let es = st.exitNodeState else {
        m.offerTooltip = s("exit.daemon.old")
        m.useTooltip = m.offerTooltip
        return m
    }

    m.offerChecked = es.offering
    if !es.supported {
        m.offerTooltip = s("exit.unsupported", es.unsupportedReason)
    } else if !es.offerError.isEmpty {
        m.offerEnabled = true
        m.offerTooltip = s("exit.offer.error", es.offerError)
    } else {
        m.offerEnabled = true
        if es.offering && !es.users.isEmpty { m.offerTooltip = s("exit.inuse", es.users.count) }
    }

    m.useEnabled = es.clientSupported
    m.noneEnabled = es.clientSupported
    if !es.clientSupported { m.useTooltip = s("exit.use.unsupported") }
    var using = ""
    if let u = es.using {
        using = u.ip
        m.noneChecked = false
        // A top-level row ("Exit node: <name> (…)"); clip the name so a long
        // hostname can't stretch the menu width.
        let name = clip(u.hostname.isEmpty ? u.ip : u.hostname, maxHeaderName)
        m.header = u.state == "active" ? s("exit.via", name, u.path) : s("exit.state", name, u.state)
    } else if es.offering {
        m.header = s("exit.sharing")
    } else {
        m.header = s("exit.off")
    }

    for c in es.candidates.prefix(maxExitMenuItems) {
        m.items.append(exitCandidateItem(c, using: using, s))
    }
    if m.items.isEmpty && m.useTooltip.isEmpty { m.useTooltip = s("exit.nodevices") }
    return m
}

func exitCandidateItem(_ c: ExitCandidate, using: String, _ s: TrayStrings) -> ExitMenuItem {
    let host = c.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
    let label = host.isEmpty ? c.ip : "\(host) (\(c.ip))"
    var tags = [c.online ? c.path : s("tag.offline")]
    switch c.offers {
    case "yes": tags.append(s("tag.offers"))
    case "no": tags.append(s("tag.notexit"))
    default: break
    }
    var it = ExitMenuItem(ip: c.ip, name: firstNonEmpty(host, c.ip), title: label + " · " + tags.joined(separator: ", "),
                          checked: c.ip == using, enabled: c.online && c.offers != "no")
    if !c.online {
        it.tooltip = s("exit.cand.offline")
    } else if c.offers == "no" {
        it.tooltip = s("exit.cand.notenabled", s("exit.offer.title"))
    } else if c.path != "direct" {
        it.tooltip = s("exit.cand.relayed")
    } else {
        it.tooltip = s("exit.cand.use", label)
    }
    if it.checked { it.enabled = true } // always allow re-selecting the active one
    return it
}

/// Adds each candidate's last ping to its title, so picking an exit node
/// shows how far each one is.
public func withExitLatency(_ state: ExitMenuState, _ latency: [String: PingResult],
                            _ s: TrayStrings = .current) -> ExitMenuState {
    if latency.isEmpty { return state }
    var out = state
    out.items = state.items.map { item in
        var it = item
        if let r = latency[it.ip], r.sent > 0 {
            it.title += " · " + (r.received > 0 ? s("latency.ms", r.avgMs) : s("latency.noreply"))
        }
        return it
    }
    return out
}
