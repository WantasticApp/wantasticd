#if os(macOS)
import SwiftUI
import WantasticConsole
import WantasticDevicePages
import WantasticKit

/// One action of the bar under a device or peer title.
struct BarAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    var enabled = true
    /// Tooltip and VoiceOver hint: why it is dimmed, or what it does.
    var help: String
    var busy = false
    let run: () -> Void
}

/// The action bar under a device or peer title: labelled buttons of one
/// size, the primary action prominent, and as many as fit in the width; the
/// rest (and the remote-access kinds the device does not offer, with the
/// reason) go in a trailing More… menu. Order: the primary first, then the
/// detected remote kinds (SSH, Screen Share, Remote Desktop), Web page,
/// Winbox, Ping.
struct ActionBar: View {
    let model: MainWindowModel
    let name: String
    let publicKey: String
    let address: String
    let online: Bool
    var web: (() -> Void)?
    var winbox: (() -> Void)?
    var ping: (() -> Void)?
    var pinging = false

    @State private var widths: [String: CGFloat] = [:]
    @State private var moreWidth: CGFloat = 80
    @State private var available: CGFloat = 0
    private let spacing: CGFloat = 8

    /// The prominent action: Winbox for a RouterOS device, else the first
    /// detected remote kind, else the web page, else Ping.
    static func primaryID(remote: [RemoteKind], hasWeb: Bool, hasWinbox: Bool, hasPing: Bool) -> String? {
        if hasWinbox { return "winbox" }
        if let first = RemoteKind.allCases.first(where: remote.contains) { return first.actionID }
        if hasWeb { return "web" }
        return hasPing ? "ping" : nil
    }

    var body: some View {
        let (items, absent) = actions()
        let count = TabStrip.visibleCount(widths: items.map { widths[$0.id] ?? 100 }, available: available,
                                          moreWidth: moreWidth, spacing: spacing)
        let shown = Array(items.prefix(count))
        let overflow = Array(items.dropFirst(count))
        HStack(spacing: spacing) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, item in
                button(item, prominent: i == 0)
            }
            if !overflow.isEmpty || !absent.isEmpty {
                moreMenu(overflow, absent: absent)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
        .background(alignment: .topLeading) {
            // Natural widths of every labelled button, measured unseen.
            HStack(spacing: spacing) {
                ForEach(items) { item in
                    button(item, prominent: false)
                        .fixedSize()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths[item.id] = $0 }
                }
                moreMenu([], absent: [])
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { moreWidth = $0 }
            }
            .fixedSize()
            .hidden()
            .accessibilityHidden(true)
        }
    }

    /// The available actions in bar order (primary first), and the remote
    /// kinds the device does not offer (for the More menu).
    private func actions() -> ([BarAction], [BarAction]) {
        let d = model.deviceStrings
        let endpoints = model.endpoints(publicKey: publicKey)
        let access = model.directAccess(publicKey: publicKey, name: name, address: address, online: online)
        var items: [BarAction] = []
        var absent: [BarAction] = []
        for kind in RemoteKind.allCases {
            let title = d.remoteTitle(kind)
            if let endpoint = endpoints.first(where: { $0.kind == kind }) {
                let reason = d.reason(access)
                items.append(BarAction(id: kind.actionID, title: title, symbol: kind.symbol,
                                       help: reason ?? d.remoteTo(kind, device: name)) {
                    if access == .ok {
                        model.openRemote(kind, name: name, publicKey: publicKey, address: address, port: endpoint.port,
                                         nla: endpoint.requiresNLA)
                    } else {
                        model.launcher.explain(access)
                    }
                })
            } else {
                absent.append(BarAction(id: kind.actionID, title: title, symbol: kind.symbol, enabled: false,
                                        help: model.mac("action.notDetected", ["kind": title])) {})
            }
        }
        if let web {
            items.append(BarAction(id: "web", title: d("action.web"), symbol: "globe", help: d("action.web"), run: web))
        }
        if let winbox {
            items.append(BarAction(id: "winbox", title: d("action.winbox"), symbol: "square.grid.3x3",
                                   help: d("action.winbox"), run: winbox))
        }
        if let ping {
            items.append(BarAction(id: "ping", title: d("action.ping"), symbol: "wave.3.right", help: d("action.ping"),
                                   busy: pinging, run: ping))
        }
        let remote = endpoints.map(\.kind)
        if let first = Self.primaryID(remote: remote, hasWeb: web != nil, hasWinbox: winbox != nil, hasPing: ping != nil),
           let i = items.firstIndex(where: { $0.id == first }), i > 0 {
            items.insert(items.remove(at: i), at: 0)
        }
        return (items, absent)
    }

    @ViewBuilder
    private func button(_ item: BarAction, prominent: Bool) -> some View {
        let b = Button(action: item.run) {
            HStack(spacing: 5) {
                if item.busy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: item.symbol)
                }
                Text(item.title).lineLimit(1)
            }
        }
        .disabled(!item.enabled)
        .help(item.help)
        .accessibilityLabel(item.title)
        .accessibilityHint(item.help == item.title ? "" : item.help)
        .accessibilityIdentifier("device-action-\(item.id)")
        if prominent {
            b.buttonStyle(.borderedProminent)
        } else {
            b.buttonStyle(.bordered)
        }
    }

    private func moreMenu(_ overflow: [BarAction], absent: [BarAction]) -> some View {
        Menu {
            ForEach(overflow) { item in
                Button(action: item.run) { Label(item.title, systemImage: item.symbol) }
            }
            if !absent.isEmpty {
                if !overflow.isEmpty { Divider() }
                Section(model.mac("action.notOffered")) {
                    ForEach(absent) { item in
                        // Dimmed, with the reason in the title: a disabled
                        // menu item shows no tooltip.
                        Button {} label: { Label(item.help, systemImage: item.symbol) }.disabled(true)
                    }
                }
            }
        } label: {
            Label(model.mac("action.more"), systemImage: "ellipsis.circle")
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .fixedSize()
        .help(model.mac("action.more"))
        .accessibilityIdentifier("device-action-more")
    }
}
#endif
