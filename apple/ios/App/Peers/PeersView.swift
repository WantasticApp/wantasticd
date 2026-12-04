import SwiftUI
import WantasticAppModel
import WantasticControl

/// Peers (ios/APP_PLAN.md section 4.2): the tunnel's own view of the
/// network, rows keyed by public key. A split view in regular width.
struct PeersTab: View {
    @Bindable var model: AppModel
    @State private var selection: String?
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        if sizeClass == .regular {
            NavigationSplitView {
                PeersList(model: model, selection: $selection)
            } detail: {
                if let key = selection, let peer = model.controller.status?.peers.first(where: { $0.publicKey == key }) {
                    NavigationStack { PeerDetailView(model: model, peer: peer) }
                } else {
                    ContentUnavailableView(model.strings("peers.title"), systemImage: "point.3.connected.trianglepath.dotted")
                }
            }
        } else {
            NavigationStack { PeersList(model: model, selection: nil) }
        }
    }
}

struct PeersList: View {
    @Bindable var model: AppModel
    var selection: Binding<String?>?
    @State private var query = ""

    private var s: IOSStrings { model.strings }

    var body: some View {
        let up = model.controller.tunnelStatus.isUp
        let peers = model.controller.status?.peers ?? []
        let sections = PeerList.sections(peers, query: query)
        Group {
            if !up {
                ContentUnavailableView {
                    Label(s("peers.disconnectedTitle"), systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text(s("peers.disconnectedBody"))
                } actions: {
                    Button(s("home.connect")) { Task { await model.connect() } }
                        .buttonStyle(.borderedProminent)
                }
            } else if sections.isEmpty && query.isEmpty {
                ContentUnavailableView(s("peers.empty"), systemImage: "point.3.connected.trianglepath.dotted",
                                       description: Text(s("peers.emptyBody")))
            } else if sections.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                list(sections)
            }
        }
        .navigationTitle(s("peers.title"))
        .searchable(text: $query, prompt: s("peers.search"))
        .toolbar {
            if up {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await model.ping(ip: nil, count: 3) }
                    } label: {
                        if model.pinging.contains("*") {
                            ProgressView()
                        } else {
                            Label(s("peers.pingAll"), systemImage: "wave.3.right")
                        }
                    }
                    .disabled(model.pinging.contains("*"))
                    .keyboardShortcut("r", modifiers: .command)
                }
            }
        }
        .refreshable { await model.controller.refresh() }
    }

    @ViewBuilder private func list(_ sections: [PeerSection]) -> some View {
        if let selection {
            List(selection: selection) { content(sections) }
        } else {
            List { content(sections) }
        }
    }

    @ViewBuilder private func content(_ sections: [PeerSection]) -> some View {
        ForEach(sections) { section in
            Section {
                ForEach(section.peers, id: \.publicKey) { peer in
                    row(peer)
                }
            } header: {
                Text(s(section.kind == .active ? "peers.active" : "peers.idle"))
            } footer: {
                if section.kind == .idle { Text(s("peers.idleFooter")) }
            }
        }
    }

    @ViewBuilder private func row(_ peer: PeerInfo) -> some View {
        if selection != nil {
            PeerRow(peer: peer, ping: model.pingResults[peer.assignedIP], strings: s)
                .tag(peer.publicKey)
                .modifier(PeerActions(model: model, peer: peer))
        } else {
            NavigationLink {
                PeerDetailView(model: model, peer: peer)
            } label: {
                PeerRow(peer: peer, ping: model.pingResults[peer.assignedIP], strings: s)
            }
            .modifier(PeerActions(model: model, peer: peer))
        }
    }
}

struct PeerRow: View {
    let peer: PeerInfo
    let ping: PingResult?
    let strings: IOSStrings

    var body: some View {
        let badge = PeerBadge.of(peer, lastPing: ping)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(PeerList.displayName(peer)).font(.headline)
                Spacer()
                if let text = PeerList.pingText(ping, strings) {
                    Text(text).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Text(strings.ltr(peer.assignedIP))
                .font(.subheadline.monospaced())
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { badgeLabel(badge); handshake }
                VStack(alignment: .leading, spacing: 2) { badgeLabel(badge); handshake }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func badgeLabel(_ badge: PeerBadge) -> some View {
        Label(strings(badge.titleKey), systemImage: badge.symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(badge == .direct ? Color.green : Color.secondary)
    }

    private var handshake: some View {
        Text(PeerList.handshakeText(peer, strings))
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

/// Swipe and context actions: Ping, Copy IP, Copy public key.
struct PeerActions: ViewModifier {
    let model: AppModel
    let peer: PeerInfo

    func body(content: Content) -> some View {
        let s = model.strings
        content
            .swipeActions(edge: .trailing) {
                Button(s("peers.ping"), systemImage: "wave.3.right") {
                    Task { await model.ping(ip: peer.assignedIP, count: 1) }
                }
                .tint(.accentColor)
                Button(s("peers.copyIP"), systemImage: "doc.on.doc") { Clipboard.copy(peer.assignedIP) }
                    .tint(.gray)
            }
            .contextMenu {
                Button(s("peers.ping"), systemImage: "wave.3.right") {
                    Task { await model.ping(ip: peer.assignedIP, count: 1) }
                }
                Button(s("peers.copyIP"), systemImage: "doc.on.doc") { Clipboard.copy(peer.assignedIP) }
                Button(s("peers.copyKey"), systemImage: "key") { Clipboard.copy(peer.publicKey) }
            }
    }
}

/// One peer: addresses, the path with an explanation, endpoint, P2P state,
/// last handshake, traffic and a 4-echo ping.
struct PeerDetailView: View {
    @Bindable var model: AppModel
    let peer: PeerInfo

    private var s: IOSStrings { model.strings }

    var body: some View {
        // The latest copy of this peer, keyed by its public key.
        let current = model.controller.status?.peers.first { $0.publicKey == peer.publicKey } ?? peer
        let ping = model.pingResults[current.assignedIP]
        let badge = PeerBadge.of(current, lastPing: ping)
        let pinging = model.pinging.contains(current.assignedIP)
        Form {
            Section {
                CopyableRow(title: s("peers.address"), value: current.assignedIP, display: s.ltr(current.assignedIP),
                            copyTitle: s("peers.copyIP"))
                if !current.endpoint.isEmpty, badge == .direct {
                    CopyableRow(title: s("peers.endpoint"), value: current.endpoint, display: s.ltr(current.endpoint),
                                copyTitle: s("common.copy"))
                }
                LabeledContent(s("peers.p2p"), value: PeerList.p2pText(current, s))
                LabeledContent(s("peers.lastHandshake"), value: PeerList.handshakeText(current, s))
                LabeledContent(s("peers.traffic"), value: s("home.trafficValue", ["rx": s.bytes(current.rxBytes),
                                                                                  "tx": s.bytes(current.txBytes)]))
            }
            Section {
                Label(s(badge.titleKey), systemImage: badge.symbol)
                    .foregroundStyle(badge == .direct ? Color.green : Color.primary)
            } header: {
                Text(s("peers.path"))
            } footer: {
                Text(s(badge.explanationKey))
            }
            Section {
                Button {
                    Task { await model.ping(ip: current.assignedIP, count: 4) }
                } label: {
                    HStack {
                        Label(pinging ? s("peers.pinging") : s("peers.ping"), systemImage: "wave.3.right")
                        Spacer()
                        if pinging { ProgressView() }
                    }
                }
                .disabled(pinging)
                if let ping, ping.sent > 0 {
                    Text(PeerList.pingDetail(ping, s)).font(.callout.monospacedDigit())
                    if let path = PeerList.pingPath(ping, s) {
                        Text(path).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                CopyableRow(title: s("peers.publicKey"), value: current.publicKey, copyTitle: s("peers.copyKey"))
            }
        }
        .navigationTitle(PeerList.displayName(current))
        .navigationBarTitleDisplayMode(.inline)
    }
}
