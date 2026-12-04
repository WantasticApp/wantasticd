import SwiftUI
import WantasticAppModel
import WantasticConsole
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
    /// A status has been read since this list appeared.
    @State private var loadedOnce = false
    @Environment(\.reducedMotion) private var reduced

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
            } else if model.controller.status == nil && !loadedOnce {
                // Up, the first status not read yet: placeholder rows (only
                // before the first read; a later failed read keeps the list
                // usable instead of turning it into placeholders).
                PeersSkeleton()
            } else if sections.isEmpty && query.isEmpty {
                ContentUnavailableView(s("peers.empty"), systemImage: "point.3.connected.trianglepath.dotted",
                                       description: Text(s("peers.emptyBody")))
            } else if sections.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                list(sections)
                    .animation(Motion.list(reduced), value: Self.signature(sections))
            }
        }
        .navigationTitle(s("peers.title"))
        .adaptiveTitleDisplay()
        .searchable(text: $query, prompt: s("peers.search"))
        .toolbar {
            if up {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await model.ping(ip: nil, count: 3, userStarted: true) }
                    } label: {
                        if model.pinging.contains("*") {
                            ProgressView()
                        } else {
                            Label(s("peers.pingAll"), systemImage: "wave.3.right")
                        }
                    }
                    .disabled(model.pinging.contains("*"))
                    .keyboardShortcut("r", modifiers: .command)
                    .accessibilityIdentifier("pingAll")
                }
            }
        }
        .refreshable { await model.controller.refresh() }
        .onChange(of: model.controller.status != nil, initial: true) { _, has in
            if has { loadedOnce = true }
        }
    }

    /// What a list animation follows: rows, their section and their path.
    static func signature(_ sections: [PeerSection]) -> [String] {
        sections.flatMap { section in
            section.peers.map { "\(section.id)|\($0.publicKey)|\(PeerBadge.of($0).titleKey)" }
        }
    }

    @ViewBuilder private func list(_ sections: [PeerSection]) -> some View {
        if let selection {
            List(selection: selection) { content(sections) }.denseList()
        } else {
            List { content(sections) }.denseList()
        }
    }

    @ViewBuilder private func content(_ sections: [PeerSection]) -> some View {
        ForEach(sections) { section in
            Section {
                ForEach(section.peers, id: \.publicKey) { peer in
                    row(peer).denseRow()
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
    @Environment(\.reducedMotion) private var reduced

    var body: some View {
        let badge = PeerBadge.of(peer, lastPing: ping)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(PeerList.displayName(peer)).font(.callout.weight(.semibold))
                Spacer()
                if let text = PeerList.pingText(ping, strings) {
                    Text(text).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        .contentTransition(reduced ? .opacity : .numericText())
                        .transition(.opacity)
                }
            }
            // An address never wraps inside itself; at the largest text
            // sizes it shrinks a little instead.
            Text(strings.ltr(peer.assignedIP))
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { badgeLabel(badge); handshake }
                VStack(alignment: .leading, spacing: 2) { badgeLabel(badge); handshake }
            }
        }
        .accessibilityElement(children: .combine)
        .animation(Motion.spring(reduced), value: badge)
        .animation(Motion.counter(reduced), value: PeerList.pingText(ping, strings))
    }

    /// The path badge: when a relayed peer finds its direct path the glyph
    /// morphs and the colour turns green.
    private func badgeLabel(_ badge: PeerBadge) -> some View {
        Label {
            Text(strings(badge.titleKey)).contentTransition(.opacity)
        } icon: {
            Image(systemName: badge.symbol)
                .contentTransition(reduced ? .opacity : .symbolEffect(.replace))
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(badge == .direct ? Color.green : Color.secondary)
    }

    private var handshake: some View {
        Text(PeerList.handshakeText(peer, strings))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Placeholder rows while the first status loads (static: no shimmer).
struct PeersSkeleton: View {
    var body: some View {
        List {
            Section {
                ForEach(0..<6, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("placeholder-host").font(.callout.weight(.semibold))
                        Text("10.255.255.255").font(.footnote.monospaced())
                        Text("Direct · 2 min ago").font(.caption)
                    }
                    .denseRow()
                }
            } header: {
                Text("Active")
            }
        }
        .denseList()
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
                    .font(.callout)
                LabeledContent(s("peers.lastHandshake"), value: PeerList.handshakeText(current, s))
                    .font(.callout)
                LabeledContent(s("peers.traffic"), value: s("home.trafficValue", ["rx": s.bytes(current.rxBytes),
                                                                                  "tx": s.bytes(current.txBytes)]))
                    .font(.callout)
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
        .denseList()
        .navigationTitle(PeerList.displayName(current))
        .navigationBarTitleDisplayMode(.inline)
    }
}
