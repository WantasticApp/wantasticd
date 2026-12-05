#if os(macOS)
import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticControl
import WantasticDevicePages
import WantasticKit

/// One Peers table row (keyed by public key, section 4.2).
struct PeerRow: Identifiable, Hashable {
    var id: String { publicKey }
    let publicKey: String
    let name: String
    let ip: String
    let path: String
    let pathRank: Int
    let ping: Double
    let pingText: String
    let handshake: Int64
    let handshakeText: String
    let traffic: UInt64
    let trafficText: String
    let active: Bool
    let order: Int
    let peer: PeerInfo

    static func == (a: PeerRow, b: PeerRow) -> Bool { a.publicKey == b.publicKey && a.order == b.order && a.pingText == b.pingText && a.handshakeText == b.handshakeText && a.path == b.path }
    func hash(into h: inout Hasher) { h.combine(publicKey) }
}

/// Peers (section 4.2): a table with filter and search, and the selected
/// peer's detail in the inspector.
struct PeersPane: View {
    @Bindable var model: MainWindowModel
    @State private var sortOrder: [KeyPathComparator<PeerRow>] = [KeyPathComparator(\PeerRow.order)]
    @AppStorage("macPeersInspectorWidth") private var inspectorWidth: Double = Double(MacScale.inspectorMin)
    @State private var paneWidth: CGFloat = 0

    var body: some View {
        let s = model.strings
        let up = model.controller.tunnelStatus.isUp
        let counts = PeerFilter.counts(model.peers, pings: model.pingResults)
        // The inspector is a fixed-width column of the pane (not a split
        // view column): its width never depends on its content.
        HStack(spacing: 0) {
        VStack(spacing: 0) {
            Picker("", selection: $model.peersFilter) {
                ForEach(PeerFilter.allCases) { f in
                    Text("\(s(f.titleKey)) \(counts[f] ?? 0)").tag(f)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 420)
            .padding(.vertical, 8)
            .disabled(!up)
            Divider()
            if !up {
                ContentUnavailableView {
                    Label(model.mac("status.notConnected"), systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text(model.mac("peers.disconnected"))
                } actions: {
                    Button(model.mac("home.connect")) { Task { await model.connect() } }.wtProminentButton()
                }
            } else {
                table
            }
        }
        .frame(minWidth: MacScale.peersTableMin, maxWidth: .infinity, maxHeight: .infinity)
        if model.inspectorShown {
            PaneDivider(width: $inspectorWidth, range: MacScale.inspectorRange, trailing: true)
            Group {
                if let key = model.selectedPeerKey, let peer = model.tunnelPeer(publicKey: key) {
                    PeerInspector(model: model, peer: peer)
                } else {
                    ContentUnavailableView(model.mac("peers.select"), systemImage: "sidebar.right")
                }
            }
            // Draggable, and never so wide that the table loses its minimum.
            .frame(width: paneWidth > 0
                   ? min(CGFloat(inspectorWidth), max(MacScale.inspectorRange.lowerBound, paneWidth - MacScale.peersTableMin - 1))
                   : MacScale.inspectorMin, alignment: .top)
            .frame(maxHeight: .infinity)
            .background(MacScale.pageBackground)
        }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.ping(ip: nil, count: 3) }
                } label: {
                    Label(model.mac("toolbar.pingAll"), systemImage: "wave.3.right")
                }
                .disabled(!up || model.pinging.contains("*"))
                .help(model.mac("toolbar.pingAll"))
                .accessibilityIdentifier("pingAll")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.inspectorShown.toggle()
                } label: {
                    Label(model.mac("toolbar.inspector"), systemImage: "sidebar.right")
                }
                .help(model.mac("toolbar.inspector"))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticRefresh)) { _ in
            Task { await model.ping(ip: nil, count: 3) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticToggleInspector)) { _ in
            model.inspectorShown.toggle()
        }
    }

    private var rows: [PeerRow] {
        let s = model.strings
        let sections = model.peersFilter.sections(model.peers, query: "", pings: model.pingResults)
        var out: [PeerRow] = []
        for section in sections {
            for p in section.peers {
                let ping = model.pingResults[p.assignedIP]
                let badge = PeerBadge.of(p, lastPing: ping)
                out.append(PeerRow(publicKey: p.publicKey, name: PeerList.displayName(p), ip: p.assignedIP,
                                   path: s(badge.titleKey), pathRank: badge == .direct ? 0 : (badge == .connecting ? 1 : 2),
                                   ping: ping.map { $0.received > 0 ? $0.avgMs : .infinity } ?? .infinity,
                                   pingText: PeerList.pingText(ping, s) ?? "—", handshake: -p.lastHandshake,
                                   handshakeText: PeerList.handshakeAge(p, s), traffic: p.rxBytes + p.txBytes,
                                   trafficText: "\(bytes(p.rxBytes)) / \(bytes(p.txBytes))",
                                   active: section.kind == .active, order: out.count, peer: p))
            }
        }
        return out.sorted(using: sortOrder)
    }

    /// The app's one byte format (ByteText), in the app's language.
    private func bytes(_ n: UInt64) -> String { model.consoleStrings.bytes(Int64(clamping: n)) }

    private var table: some View {
        let rows = self.rows
        return Table(rows, selection: Binding(get: { model.selectedPeerKey }, set: { model.selectedPeerKey = $0 }),
                     sortOrder: $sortOrder) {
            TableColumn(model.mac("peers.col.name"), value: \.name) { row in
                HStack(spacing: 8) {
                    let badge = PeerBadge.of(row.peer, lastPing: model.pingResults[row.ip])
                    WTIconCircle(row.active ? badge.symbol : "moon.zzz.fill", tint: row.active ? badgeTint(badge) : .exitOff,
                                 size: MacScale.rowIcon)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.name).fontWeight(.medium)
                            .foregroundStyle(row.active ? Color.primary : WTColor.textSecondary)
                            .lineLimit(1)
                        ltrText(row.ip).font(.caption.monospaced()).foregroundStyle(WTColor.textSecondary)
                    }
                }
                .padding(.vertical, 2)
                .help(row.active ? row.name : model.strings("peers.idleFooter"))
            }
            .width(min: 130, ideal: 170)
            TableColumn(model.mac("peers.col.path"), value: \.pathRank) { row in
                let badge = PeerBadge.of(row.peer, lastPing: model.pingResults[row.ip])
                VStack(alignment: .leading, spacing: 1) {
                    // The path wraps rather than truncating ("Connecting
                    // directly…" never becomes "Connecting di…").
                    Text(row.path).foregroundStyle(badgeTint(badge).text)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if row.pingText != "—" {
                        Text(row.pingText).monospacedDigit().foregroundStyle(WTColor.textSecondary).lineLimit(1)
                    }
                    Text(row.handshakeText).font(.caption).foregroundStyle(WTColor.textSecondary).lineLimit(1)
                }
            }
            .width(min: 96, ideal: 120)
            TableColumn(model.mac("peers.col.traffic"), value: \.traffic) { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text("↓ " + bytes(row.peer.rxBytes))
                    Text("↑ " + bytes(row.peer.txBytes)).foregroundStyle(WTColor.textSecondary)
                }
                .font(.callout)
                .monospacedDigit()
                .lineLimit(1)
            }
            .width(min: 90, ideal: 110)
            TableColumn(model.mac("peers.col.access")) { row in
                let endpoints = model.endpoints(publicKey: row.publicKey)
                HStack(spacing: 2) {
                    ForEach(endpoints) { e in
                        RemoteButton(model: model, kind: e.kind, name: row.name, publicKey: row.publicKey,
                                     address: row.ip, port: e.port, nla: e.requiresNLA, online: true)
                    }
                    if endpoints.isEmpty {
                        // Nothing detected yet: say so quietly instead of
                        // leaving the cell blank.
                        Text("—").foregroundStyle(WTColor.textSecondary.opacity(0.6))
                            .help(model.mac("peers.accessNone"))
                            .accessibilityLabel(model.mac("peers.accessNone"))
                    }
                }
            }
            .width(min: 52, ideal: 70)
        }
        .alternatingRowBackgrounds(.disabled)
        .contextMenu(forSelectionType: String.self) { keys in
            if let key = keys.first, let row = rows.first(where: { $0.publicKey == key }) {
                PeerContextMenu(model: model, row: row)
            }
        } primaryAction: { keys in
            guard let key = keys.first else { return }
            if let device = model.consoleDevice(publicKey: key) {
                model.openDevice(device.id)
            } else {
                model.selectedPeerKey = key
                model.inspectorShown = true
            }
        }
        .onCopyCommand {
            guard let key = model.selectedPeerKey, let p = model.tunnelPeer(publicKey: key) else { return [] }
            return [NSItemProvider(object: p.assignedIP as NSString)]
        }
        // Something useful in the inspector from the start: the first peer.
        .task(id: rows.map(\.publicKey)) {
            if model.selectedPeerKey == nil || !rows.contains(where: { $0.publicKey == model.selectedPeerKey }) {
                model.selectedPeerKey = rows.first?.publicKey
            }
        }
        .overlay {
            if rows.isEmpty {
                if model.peers.isEmpty {
                    ContentUnavailableView(model.mac("peers.empty"), systemImage: "point.3.connected.trianglepath.dotted")
                } else {
                    ContentUnavailableView(model.mac("peers.filterEmpty"), systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .accessibilityIdentifier("peersTable")
    }

    private func s(_ text: String) -> String { model.strings.ltr(text) }
}

struct PeerContextMenu: View {
    let model: MainWindowModel
    let row: PeerRow

    var body: some View {
        let m = model.mac
        Button(m("peers.ping")) { Task { await model.ping(ip: row.ip, count: 4) } }
        Button(m("peers.copyIP")) { model.copy(row.ip) }
        Button(m("peers.copyKey")) { model.copy(row.publicKey) }
        let endpoints = model.endpoints(publicKey: row.publicKey)
        if !endpoints.isEmpty {
            Divider()
            ForEach(endpoints) { e in
                Button(model.deviceStrings.remoteTitle(e.kind)) {
                    model.openRemote(e.kind, name: row.name, publicKey: row.publicKey, address: row.ip, port: e.port,
                                     nla: e.requiresNLA)
                }
            }
        }
        if model.exitPicker.rows.contains(where: { $0.ip == row.ip && $0.enabled }) {
            Divider()
            Button(m("peers.useAsExit")) { Task { await model.useExit(ip: row.ip, name: row.name) } }
        }
        if let device = model.consoleDevice(publicKey: row.publicKey) {
            Divider()
            Button(m("peers.openDevice")) { model.openDevice(device.id) }
            Button(model.deviceStrings("action.newWindow")) { model.hooks.openDeviceWindow(device.id) }
        }
    }
}

/// Peer detail (iOS section 5.3): title, the action bar, a latency chart
/// from one short ping when it opens, the connection card with its
/// explanation inside, the key, and the device page link.
struct PeerInspector: View {
    let model: MainWindowModel
    let peer: PeerInfo

    var body: some View {
        let s = model.strings
        let ping = model.pingResults[peer.assignedIP]
        let badge = PeerBadge.of(peer, lastPing: ping)
        let name = PeerList.displayName(peer)
        let device = model.consoleDevice(publicKey: peer.publicKey)
        let run = model.devicePing("peer:" + peer.publicKey)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    WTIconCircle(badge.symbol, tint: badgeTint(badge), size: MacScale.headerIcon)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                        Text(s(badge.titleKey)).foregroundStyle(badgeTint(badge).text)
                    }
                }
                let web = device.flatMap { d in
                    WebPortPicker.choose(ports: d.discoveredPorts, family: d.fingerprint?.osFamily ?? d.deviceFamily) == nil ? nil : d
                }
                ActionBar(model: model, name: name, publicKey: peer.publicKey, address: peer.assignedIP, online: true,
                              web: web.map { d in { DeviceActions.openWeb(model: model, device: d) } },
                              winbox: device.flatMap { DeviceTabCatalog.isRouterOS($0) ? $0 : nil }
                                .map { _ in { model.launcher.winbox(address: peer.assignedIP, user: "") } },
                              ping: { startPing(run, count: 10) }, pinging: run.running)
                    .controlSize(.small)
                LatencyCard(model: model, run: run, title: model.deviceStrings("ov.latency"), start: { startPing(run, count: 10) },
                            compact: true)
                MacSection(model.mac("peers.connection"), footer: s(badge.explanationKey)) {
                    ValueRow(label: model.mac("peers.col.ip"), value: peer.assignedIP, mono: true, copyable: true)
                    RowDivider()
                    ValueRow(label: model.mac("peers.endpoint"), value: peer.endpoint.isEmpty ? "—" : peer.endpoint,
                             mono: true, copyable: !peer.endpoint.isEmpty)
                    RowDivider()
                    ValueRow(label: model.mac("peers.p2p"), value: PeerList.p2pText(peer, s))
                    RowDivider()
                    ValueRow(label: model.mac("peers.handshake"), value: PeerList.handshakeAge(peer, s))
                    RowDivider()
                    ValueRow(label: model.mac("peers.traffic"),
                             value: "↓ \(model.consoleStrings.bytes(Int64(clamping: peer.rxBytes)))  ↑ \(model.consoleStrings.bytes(Int64(clamping: peer.txBytes)))")
                }
                MacSection(model.mac("peers.keys")) {
                    ValueRow(label: model.mac("home.publicKey"), value: peer.publicKey, mono: true, copyable: true)
                }
                if let device {
                    Button {
                        model.openDevice(device.id)
                    } label: {
                        Label(model.mac("peers.openDevice"), systemImage: "chevron.forward")
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(16)
        }
        .task(id: peer.publicKey) {
            // One short ping when the peer opens; the one-shot access check
            // only for a peer without the agent's report.
            if !run.hasRun { startPing(run, count: 5) }
            let access = model.directAccess(publicKey: peer.publicKey, name: name, address: peer.assignedIP, online: true)
            await model.runCheck(publicKey: peer.publicKey, address: peer.assignedIP, access: access)
        }
    }

    private func startPing(_ run: PingRun, count: Int) {
        run.start(model: model, address: peer.assignedIP, deviceID: nil, fromMac: true, count: count)
    }
}

#endif
