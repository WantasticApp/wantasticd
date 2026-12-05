import SwiftUI
import WantasticKit
import WantasticAppModel
import WantasticConsole
import WantasticControl

/// Peers (ios/UI_REDESIGN.md section 5): the tunnel's own view of the
/// network, rows keyed by public key, filtered All / Direct / Relayed. A
/// split view in regular width.
struct PeersTab: View {
    @Bindable var model: AppModel
    @State private var selection: String?
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        if sizeClass == .regular {
            NavigationSplitView {
                PeersList(model: model, selection: $selection)
            } detail: {
                if let key = selection {
                    NavigationStack { PeerDetailView(model: model, publicKey: key) }
                } else {
                    ContentUnavailableView(model.strings("peers.title"), systemImage: "point.3.connected.trianglepath.dotted")
                }
            }
            .onChange(of: model.peersPath, initial: true) { _, path in
                // A peer asked for from Home or search: select it.
                guard let key = path.last else { return }
                selection = key
                model.peersPath = []
            }
        } else {
            NavigationStack(path: $model.peersPath) {
                PeersList(model: model, selection: nil)
                    .navigationDestination(for: String.self) { key in PeerDetailView(model: model, publicKey: key) }
            }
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
        let filter = model.peersFilter
        let all = PeerList.sections(peers, query: query)
        let sections = filter.sections(peers, query: query, pings: model.pingResults)
        Group {
            if !up {
                ContentUnavailableView {
                    Label(s("peers.disconnectedTitle"), systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text(s("peers.disconnectedBody"))
                } actions: {
                    Button {
                        Task { await model.connect() }
                    } label: {
                        Label(s("home.connect"), systemImage: "power").font(.headline).padding(.horizontal, WTSpace.s)
                    }
                    .controlSize(.large)
                    .wtProminentButton(tint: WTColor.accent)
                    .accessibilityIdentifier("peersConnect")
                }
            } else if model.controller.status == nil && !loadedOnce {
                // Up, the first status not read yet: placeholder rows (only
                // before the first read; a later failed read keeps the list
                // usable instead of turning it into placeholders).
                PeersSkeleton()
            } else if all.isEmpty && query.isEmpty {
                ContentUnavailableView(s("peers.empty"), systemImage: "point.3.connected.trianglepath.dotted",
                                       description: Text(s("peers.emptyBody")))
            } else if all.isEmpty {
                ContentUnavailableView.search(text: query)
            } else if sections.isEmpty, let key = filter.emptyKey {
                ContentUnavailableView {
                    Label(s(key), systemImage: filter == .direct ? "arrow.left.arrow.right" : "server.rack")
                } actions: {
                    Button(s("peers.showAll")) { model.peersFilter = .all }
                        .wtSecondaryButton()
                        .accessibilityIdentifier("peersShowAll")
                }
            } else {
                list(sections)
                    .animation(Motion.list(reduced), value: Self.signature(sections))
            }
        }
        .modifier(FilterBar(enabled: up && !peers.isEmpty) { filterPicker(peers) })
        // Outside the list (disconnected, empty, filtered): the error above it.
        .safeAreaInset(edge: .top) {
            if model.peersErrorMessage != nil, !(up && !sections.isEmpty) {
                PeersError(model: model).wtCard(padding: WTSpace.m).padding(.horizontal, WTSpace.l)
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

    private func filterPicker(_ peers: [PeerInfo]) -> some View {
        let counts = PeerFilter.counts(peers, pings: model.pingResults)
        return Picker(s("peers.filterLabel"), selection: $model.peersFilter) {
            ForEach(PeerFilter.allCases) { filter in
                Text("\(s(filter.titleKey)) \(counts[filter] ?? 0)").tag(filter)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("peersFilter")
    }

    /// What a list animation follows: rows, their section and their path.
    static func signature(_ sections: [PeerSection]) -> [String] {
        sections.flatMap { section in
            section.peers.map { "\(section.id)|\($0.publicKey)|\(PeerBadge.of($0).titleKey)" }
        }
    }

    @ViewBuilder private func list(_ sections: [PeerSection]) -> some View {
        Group {
            if let selection {
                List(selection: selection) { content(sections) }
            } else {
                List { content(sections) }
            }
        }
        .listStyle(.insetGrouped)
        .denseList()
    }

    @ViewBuilder private func content(_ sections: [PeerSection]) -> some View {
        if model.peersErrorMessage != nil {
            Section { PeersError(model: model) }
        }
        ForEach(sections) { section in
            Section {
                ForEach(section.peers, id: \.publicKey) { peer in
                    row(peer, idle: section.kind == .idle).denseRow()
                }
            } header: {
                Text(s(section.kind == .active ? "peers.active" : "peers.idle"))
            } footer: {
                if section.kind == .idle { Text(s("peers.idleFooter")) }
            }
        }
    }

    @ViewBuilder private func row(_ peer: PeerInfo, idle: Bool) -> some View {
        let label = PeerRow(peer: peer, ping: model.pingResults[peer.assignedIP], strings: s, idle: idle)
        if selection != nil {
            label
                .tag(peer.publicKey)
                .modifier(PeerActions(model: model, peer: peer))
        } else {
            NavigationLink(value: peer.publicKey) { label }
                .modifier(PeerActions(model: model, peer: peer))
        }
    }
}

/// The filter rides under the glass bar on iOS 26 (`safeAreaBar`), in a
/// material inset before.
private struct FilterBar<Bar: View>: ViewModifier {
    let enabled: Bool
    @ViewBuilder let bar: () -> Bar

    func body(content: Content) -> some View {
        if !enabled {
            content
        } else if #available(iOS 26.0, *) {
            content.safeAreaBar(edge: .top) {
                bar().padding(.horizontal, WTSpace.l).padding(.vertical, WTSpace.s)
            }
        } else {
            content.safeAreaInset(edge: .top) {
                bar().padding(.horizontal, WTSpace.l).padding(.vertical, WTSpace.s).background(.bar)
            }
        }
    }
}

/// The Peers tab's last error (the tunnel's or a ping's, never an account
/// or exit-node op's), with Try again when the op can run again, and Get
/// help.
struct PeersError: View {
    @Bindable var model: AppModel

    var body: some View {
        let s = model.strings
        if let error = model.peersErrorMessage {
            InlineError(message: error, retry: model.lastFailed == nil ? nil : s("home.attention.retry"),
                        help: s("help.get"), dismiss: s("home.attention.dismiss")) {
                Task { await model.retryLastFailed() }
            } onDismiss: {
                model.errorMessage = nil
            }
        }
    }
}

/// An error at the top of a list, with "Try again" when the op can run
/// again, and "Get help".
struct InlineError: View {
    let message: String
    let retry: String?
    let help: String
    let dismiss: String
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: WTSpace.m) {
            WTIconCircle("exclamationmark.triangle.fill", tint: .danger)
            VStack(alignment: .leading, spacing: WTSpace.s) {
                Text(message).font(WTType.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: WTSpace.l) {
                    if let retry {
                        Button(retry, action: onRetry).font(WTType.body.weight(.semibold)).buttonStyle(.borderless)
                            .frame(minHeight: 44)
                    }
                    WTGetHelpButton(help)
                }
            }
            Spacer(minLength: 0)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary).font(.title3)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(dismiss)
        }
    }
}

/// A peer in two lines (section 5.2): a path circle, the name, then
/// "IP · Path · handshake"; the last ping trailing.
struct PeerRow: View {
    let peer: PeerInfo
    let ping: PingResult?
    let strings: IOSStrings
    var idle = false
    @Environment(\.reducedMotion) private var reduced

    static func tint(_ badge: PeerBadge) -> WTTint {
        switch badge {
        case .direct: return .direct
        case .relay, .relayTCP: return .relay
        case .connecting: return .heroWarn
        }
    }

    var body: some View {
        let badge = PeerBadge.of(peer, lastPing: ping)
        let pingText = PeerList.pingText(ping, strings)
        HStack(spacing: WTSpace.m) {
            WTIconCircle(badge.symbol, tint: idle ? .exitOff : Self.tint(badge))
                .contentTransition(reduced ? .opacity : .symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                Text(PeerList.displayName(peer))
                    .font(WTType.rowTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                detail(badge)
                    .font(WTType.rowDetail)
                    .foregroundStyle(WTColor.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: WTSpace.s)
            if let pingText {
                Text(pingText)
                    .font(WTType.rowDetail.monospacedDigit())
                    .foregroundStyle(WTColor.textSecondary)
                    .contentTransition(reduced ? .opacity : .numericText())
                    .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        // "alex-macbook, Direct, 14 ms, Handshake 26 sec. ago".
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([PeerList.displayName(peer), strings(badge.titleKey), pingText,
                             PeerList.handshakeText(peer, strings)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(strings.ltr(peer.assignedIP))
        .animation(Motion.spring(reduced), value: badge)
        .animation(Motion.counter(reduced), value: pingText)
    }

    /// "10.255.0.6 · Direct · Handshake 26 sec. ago": the IP monospaced and
    /// left to right, the path word in its status text colour.
    private func detail(_ badge: PeerBadge) -> Text {
        let ip = Text(strings.ltr(peer.assignedIP)).monospaced()
        let word = Text(strings(badge.titleKey)).foregroundStyle(Self.tint(badge).text)
        // One unbreakable unit ("قبل 26 ث" never splits from its number).
        let handshake = Text(PeerList.handshakeAge(peer, strings).replacingOccurrences(of: " ", with: "\u{00A0}"))
        return Text("\(ip) · \(word) · \(handshake)")
    }
}

/// Placeholder rows while the first status loads (static: no shimmer).
struct PeersSkeleton: View {
    var body: some View {
        List {
            Section {
                ForEach(0..<6, id: \.self) { _ in
                    HStack(spacing: WTSpace.m) {
                        Circle().fill(Color.secondary.opacity(0.3)).frame(width: 30, height: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("placeholder-host").font(WTType.rowTitle)
                            Text("10.255.255.255 · Direct · 2 min ago").font(WTType.rowDetail)
                        }
                    }
                    .denseRow()
                }
            } header: {
                Text("Active")
            }
        }
        .listStyle(.insetGrouped)
        .denseList()
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Swipe and context actions: Ping, Copy IP, Copy public key, Open in Console.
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
                .tint(WTColor.accent)
                Button(s("peers.copyIP"), systemImage: "doc.on.doc") { Clipboard.copy(peer.assignedIP) }
                    .tint(.gray)
            }
            .contextMenu {
                Button(s("peers.ping"), systemImage: "wave.3.right") {
                    Task { await model.ping(ip: peer.assignedIP, count: 1) }
                }
                Button(s("peers.copyIP"), systemImage: "doc.on.doc") { Clipboard.copy(peer.assignedIP) }
                Button(s("peers.copyKey"), systemImage: "key") { Clipboard.copy(peer.publicKey) }
                if let id = model.consoleDeviceID(publicKey: peer.publicKey) {
                    Button(s("peers.openConsole"), systemImage: "rectangle.3.group") { model.openConsoleDevice(id) }
                }
            }
            .accessibilityAction(named: s("peers.ping")) { Task { await model.ping(ip: peer.assignedIP, count: 1) } }
            .accessibilityAction(named: s("peers.copyIP")) { Clipboard.copy(peer.assignedIP) }
            .accessibilityAction(named: s("peers.copyKey")) { Clipboard.copy(peer.publicKey) }
    }
}

/// One peer (section 5.3): a header card with its path, Ping with min / avg
/// / max tiles, then the connection and its key.
struct PeerDetailView: View {
    @Bindable var model: AppModel
    let publicKey: String
    @State private var headerScrolledAway = false

    private var s: IOSStrings { model.strings }

    var body: some View {
        // The latest copy of this peer, keyed by its public key.
        if let current = model.controller.status?.peers.first(where: { WireGuardKey.same($0.publicKey, publicKey) }) {
            detail(current)
        } else {
            ContentUnavailableView(s("peers.title"), systemImage: "point.3.connected.trianglepath.dotted")
        }
    }

    private func detail(_ current: PeerInfo) -> some View {
        let ping = model.pingResults[current.assignedIP]
        let badge = PeerBadge.of(current, lastPing: ping)
        let pinging = model.pinging.contains(current.assignedIP)
        return List {
            if model.errorMessage != nil, model.errorContext == .ping {
                Section { PeersError(model: model) }
            }
            Section {
                VStack(spacing: WTSpace.m) {
                    WTIconCircle(badge.symbol, tint: PeerRow.tint(badge), size: 56, gradient: true)
                    Text(PeerList.displayName(current))
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    WTStatusCapsule(status(badge), tint: PeerRow.tint(badge))
                }
                .frame(maxWidth: .infinity)
                .wtCard()
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: WTSpace.m, trailing: 0))
                .listRowBackground(Color.clear)
                .accessibilityElement(children: .combine)

                Button {
                    Task { await model.ping(ip: current.assignedIP, count: 4) }
                } label: {
                    HStack(spacing: WTSpace.s) {
                        if pinging { ProgressView().tint(.white) }
                        Text(pinging ? s("peers.pinging") : s("peers.ping"))
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 30)
                }
                .controlSize(.regular)
                .wtProminentButton(tint: WTColor.accent)
                .disabled(pinging)
                .accessibilityIdentifier("peerPing")
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: WTSpace.m, trailing: 0))
                .listRowBackground(Color.clear)

                if let ping, ping.sent > 0 {
                    pingResults(ping)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: WTSpace.xs, trailing: 0))
                        .listRowBackground(Color.clear)
                }
            }
            .listRowSeparator(.hidden)

            Section {
                CopyableRow(title: s("peers.address"), value: current.assignedIP, display: s.ltr(current.assignedIP),
                            copyTitle: s("peers.copyIP"))
                if !current.endpoint.isEmpty, badge == .direct {
                    CopyableRow(title: s("peers.endpoint"), value: current.endpoint, display: s.ltr(current.endpoint),
                                copyTitle: s("common.copy"))
                }
                valueRow(s("peers.p2p"), PeerList.p2pText(current, s))
                valueRow(s("peers.lastHandshake"), PeerList.handshakeAge(current, s))
                valueRow(s("peers.traffic"), s("home.trafficValue", ["rx": s.bytes(current.rxBytes),
                                                                     "tx": s.bytes(current.txBytes)]))
            } header: {
                Text(s("peers.connection"))
            } footer: {
                Text(s(badge.explanationKey))
            }
            Section {
                CopyableRow(title: s("peers.publicKey"), value: current.publicKey, copyTitle: s("peers.copyKey"))
            } header: {
                Text(s("peers.keys"))
            }
        }
        .listStyle(.insetGrouped)
        .denseList()
        // The name is in the header card: the bar shows it only once the
        // card scrolled under it (iOS 18+; always before).
        .modifier(DetailTitleTracking(threshold: 150, scrolledAway: $headerScrolledAway))
        .navigationTitle(PeerList.displayName(current))
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(PeerList.displayName(current))
                    .font(.headline)
                    .lineLimit(1)
                    .opacity(titleVisible ? 1 : 0)
                    .accessibilityHidden(!titleVisible)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private var titleVisible: Bool {
        if #available(iOS 18.0, *) { return headerScrolledAway }
        return true
    }

    private func status(_ badge: PeerBadge) -> String {
        switch badge {
        case .direct: return s("peers.directConnection")
        case .connecting: return s(badge.titleKey)
        case .relay, .relayTCP: return s("peers.relayConnection")
        }
    }

    /// The tiles edge to edge like the card and the button above; the text
    /// lines inset like the section headers below.
    @ViewBuilder private func pingResults(_ ping: PingResult) -> some View {
        VStack(alignment: .leading, spacing: WTSpace.s) {
            if ping.received > 0 {
                HStack(spacing: WTSpace.s) {
                    WTMiniTile(value: s.milliseconds(ping.minMs), label: s("peers.min"))
                    WTMiniTile(value: s.milliseconds(ping.avgMs), label: s("peers.avg"))
                    WTMiniTile(value: s.milliseconds(ping.maxMs), label: s("peers.max"))
                }
            }
            VStack(alignment: .leading, spacing: WTSpace.xs) {
                if ping.received > 0 {
                    Text(s("peers.pingStats", ["loss": String(format: "%.0f", ping.lossPct),
                                               "jitter": s.milliseconds(ping.jitterMs)]))
                        .font(WTType.rowDetail.monospacedDigit())
                        .foregroundStyle(WTColor.textSecondary)
                } else {
                    Text(s("peers.noReply")).font(WTType.body.weight(.semibold))
                }
                if let path = PeerList.pingPath(ping, s) {
                    Text(path).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, WTSpace.xl)
        }
    }

    private func valueRow(_ title: String, _ value: String) -> some View {
        LabeledContent {
            Text(value).font(WTType.rowTitle).foregroundStyle(WTColor.textSecondary).multilineTextAlignment(.trailing)
        } label: {
            Text(title).font(WTType.rowTitle)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Whether the peer detail's header card has scrolled under the bar
/// (iOS 18 and later).
private struct DetailTitleTracking: ViewModifier {
    let threshold: CGFloat
    @Binding var scrolledAway: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > threshold
            } action: { _, away in
                withAnimation(.easeInOut(duration: 0.2)) { scrolledAway = away }
            }
        } else {
            content
        }
    }
}
