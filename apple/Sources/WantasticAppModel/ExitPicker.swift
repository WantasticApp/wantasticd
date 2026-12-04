import Foundation
import WantasticControl
import WantasticTray

/// One candidate in the exit-node picker.
public struct ExitPickerRow: Equatable, Sendable, Identifiable {
    public var ip: String
    public var name: String
    /// "Direct · 12 ms", "Relay", "Offline", "Not an exit node".
    public var detail: String
    public var checked: Bool
    public var enabled: Bool
    /// Chosen, waiting for the core to report it active.
    public var pending: Bool
    public var id: String { ip }
}

/// The exit-node picker (ios/APP_PLAN.md section 4.1): "Don't use an exit
/// node" first, then the candidates in the core's order. The rules for what
/// can be chosen are the tray's (`deriveExitMenu`).
public struct ExitPickerState: Equatable, Sendable {
    public var noneChecked: Bool
    public var noneEnabled: Bool
    public var rows: [ExitPickerRow]
    /// Shown instead of rows: no candidate, not connected, or not supported.
    public var message: String?

    public static func derive(status st: StatusResponse?, latency: [String: PingResult] = [:], pendingIP: String? = nil,
                              tunnelRunning: Bool, strings s: IOSStrings) -> ExitPickerState {
        let menu = deriveExitMenu(st, tunnelRunning: tunnelRunning, s.tray)
        let candidates = st?.exitNodeState?.candidates ?? []
        let using = st?.exitNodeState?.using
        var rows: [ExitPickerRow] = []
        var seen = Set<String>()
        for (index, item) in menu.items.enumerated() where seen.insert(item.ip).inserted {
            let c = index < candidates.count && candidates[index].ip == item.ip
                ? candidates[index] : candidates.first { $0.ip == item.ip }
            var tags: [String] = []
            if let c {
                if !c.online {
                    tags.append(s("exit.offline"))
                } else if c.offers == "no" {
                    tags.append(s("exit.notOffered"))
                } else {
                    tags.append(c.path == "direct" ? s("exit.direct") : s("exit.relay"))
                }
            }
            if let text = PeerList.pingText(latency[item.ip], s) { tags.append(text) }
            let pending = pendingIP == item.ip && !(using?.ip == item.ip && using?.state == "active")
            rows.append(ExitPickerRow(ip: item.ip, name: item.name, detail: tags.joined(separator: " · "),
                                      checked: item.checked && pendingIP == nil, enabled: item.enabled && pendingIP == nil,
                                      pending: pending))
        }
        var message: String?
        if !tunnelRunning {
            message = s("home.connectFirst")
        } else if let es = st?.exitNodeState, !es.clientSupported {
            message = s("exit.unsupported")
        } else if rows.isEmpty {
            message = s("exit.empty")
        }
        return ExitPickerState(noneChecked: menu.noneChecked && pendingIP == nil,
                               noneEnabled: menu.noneEnabled && tunnelRunning && pendingIP == nil,
                               rows: rows, message: message)
    }
}
