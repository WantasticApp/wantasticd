#if os(macOS)
import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// The Network pages, native (they opened the browser before): Exit nodes
// and Local access act on this Mac's tunnel (the tray's own operations);
// Topology and Access control read the console account with the web
// console's calls.

/// A page heading: title and one plain sentence.
struct PageHeading: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.largeTitle.weight(.semibold))
            Text(subtitle).foregroundStyle(WTColor.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Not connected: what the page needs, and the one action that gives it.
struct NeedsTunnel: View {
    let model: MainWindowModel
    let symbol: String

    var body: some View {
        ContentUnavailableView {
            Label(model.mac("status.notConnected"), systemImage: symbol)
        } description: {
            Text(model.mac("network.needsTunnel"))
        } actions: {
            Button(model.mac("home.connect")) { Task { await model.connect() } }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isSignedIn)
        }
        .frame(maxWidth: .infinity, minHeight: 280)
    }
}

// MARK: - Exit nodes

struct ExitNodesPage: View {
    let model: MainWindowModel
    @State private var query = ""

    var body: some View {
        let m = model.mac
        let up = model.controller.tunnelStatus.isUp
        let home = model.home
        ScrollView {
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                PageHeading(title: m("sidebar.exitNodes"), subtitle: m("exit.subtitle"))
                if !up {
                    NeedsTunnel(model: model, symbol: "arrow.up.forward.circle")
                } else {
                    let picker = model.exitPicker
                    let rows = picker.rows.filter {
                        query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.ip.contains(query)
                    }
                    let fastest = picker.rows.filter(\.enabled)
                        .min { (model.pingResults[$0.ip]?.avgMs ?? .infinity) < (model.pingResults[$1.ip]?.avgMs ?? .infinity) }
                    MacSection(m("exit.use"), footer: picker.message, accessory: {
                        TextField(m("home.exitSearch"), text: $query)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 220)
                    }) {
                        exitRow(title: model.strings("home.exitNone"), detail: m("exit.noneDetail"), checked: picker.noneChecked,
                                pending: false, enabled: picker.noneEnabled, fastest: false, id: "exit-none") {
                            Task { await model.stopUsingExit() }
                        }
                        ForEach(rows) { row in
                            RowDivider(inset: 48)
                            exitRow(title: row.name, detail: row.detail, checked: row.checked, pending: row.pending,
                                    enabled: row.enabled, fastest: row.ip == fastest?.ip && model.pingResults[row.ip] != nil,
                                    id: "exit-\(row.ip)") {
                                Task { await model.useExit(ip: row.ip, name: row.name) }
                            }
                        }
                        if picker.rows.isEmpty {
                            RowDivider()
                            Text(m("exit.noneOffered")).foregroundStyle(WTColor.textSecondary).padding(14)
                        }
                    }
                    if picker.message != nil {
                        HStack { Spacer(); WTGetHelpButton(model.strings("help.get")) }
                    }
                }
                MacSection(m("exit.offer"), footer: up ? m("home.offerFooterMac") : m("home.connectToChange")) {
                    ShareToggleRow(toggle: home.offer, symbol: "arrow.up.forward.circle", tint: .exit, id: "offerToggle") { on in
                        Task { await model.setExitOffer(on) }
                    }
                }
            }
            .macPane()
        }
        .background(MacScale.pageBackground)
        // One latency read for the list when the page opens.
        .task(id: up) { if up { await model.ping(ip: nil, count: 1) } }
    }

    private func exitRow(title: String, detail: String, checked: Bool, pending: Bool, enabled: Bool, fastest: Bool,
                         id: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(checked ? Color.accentColor : WTColor.textSecondary)
                .font(.title3)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.body.weight(.medium))
                    if fastest { WTStatusCapsule(model.mac("home.fastest"), tint: .direct) }
                }
                if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(WTColor.textSecondary) }
            }
            Spacer()
            if pending { ProgressView().controlSize(.small) }
            if !checked {
                Button(model.mac("exit.useButton"), action: action)
                    .controlSize(.small)
                    .disabled(!enabled || pending)
                    .accessibilityIdentifier(id)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .opacity(enabled || checked ? 1 : 0.55)
    }
}

/// A sharing switch row (Local access, Exit offer).
struct ShareToggleRow: View {
    let toggle: HomeToggle
    let symbol: String
    let tint: WTTint
    let id: String
    let set: (Bool) -> Void

    var body: some View {
        HStack(spacing: 10) {
            WTIconCircle(symbol, tint: tint, size: MacScale.rowIcon)
            Text(toggle.title)
            Spacer()
            if toggle.pending { ProgressView().controlSize(.small) }
            Toggle("", isOn: Binding(get: { toggle.isOn }, set: set))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!toggle.enabled || toggle.pending)
                .accessibilityLabel(toggle.title)
                .accessibilityIdentifier(id)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - Local access

struct LocalAccessPage: View {
    let model: MainWindowModel

    var body: some View {
        let m = model.mac
        let up = model.controller.tunnelStatus.isUp
        let sharing = (model.devices?.peers.value ?? [])
            .map { ($0, LocalSubnets.of($0)) }
            .filter { !$0.1.isEmpty }
        ScrollView {
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                PageHeading(title: m("sidebar.localAccess"), subtitle: m("local.subtitle"))
                MacSection(m("local.thisMac"), footer: up ? m("local.footer") : m("home.connectToChange")) {
                    ShareToggleRow(toggle: model.home.localAccess, symbol: "house", tint: .direct, id: "localToggle") { on in
                        Task { await model.setLocalAccess(on) }
                    }
                }
                MacSection(m("local.devices"), footer: model.consoleSignedIn ? m("local.devicesNote") : m("network.signInNote")) {
                    if sharing.isEmpty {
                        Text(model.consoleSignedIn ? m("local.none") : m("network.signedOut"))
                            .foregroundStyle(WTColor.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                    ForEach(Array(sharing.enumerated()), id: \.element.0.id) { i, item in
                        if i > 0 { RowDivider(inset: 48) }
                        Button { model.openDevice(item.0.id) } label: {
                            HStack(spacing: 10) {
                                WTIconCircle(item.0.isOnline ? "house.fill" : "moon.zzz.fill", tint: item.0.isOnline ? .direct : .exitOff,
                                             size: MacScale.rowIcon)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.0.displayName).font(.body.weight(.medium))
                                    ltrText(item.1.joined(separator: ", ")).font(.subheadline.monospaced())
                                        .foregroundStyle(WTColor.textSecondary)
                                }
                                Spacer()
                                StatusWord(text: item.0.isOnline ? model.deviceStrings("header.online") : model.deviceStrings("header.offline"),
                                           online: item.0.isOnline)
                                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(WTColor.textSecondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .macPane()
        }
        .background(MacScale.pageBackground)
    }
}

// MARK: - Topology

/// The account's network as the hub sees it: the hub in the middle, every
/// device around it (shape and word for its state), direct device-to-device
/// links drawn between them. Click a device to open it.
struct TopologyPage: View {
    let model: MainWindowModel
    @State private var graph: TopologyGraph?
    @State private var error: String?
    @State private var loading = false
    @State private var hovered: String?

    var body: some View {
        let m = model.mac
        ScrollView {
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                HStack(alignment: .bottom) {
                    PageHeading(title: m("sidebar.topology"), subtitle: m("topology.subtitle"))
                    Spacer()
                    if loading { ProgressView().controlSize(.small) }
                    Button { Task { await load() } } label: { Label(model.mac("toolbar.refresh"), systemImage: "arrow.clockwise") }
                        .disabled(loading)
                }
                if let graph {
                    figures(graph)
                    TopologyDiagram(graph: graph, hovered: $hovered) { node in open(node) }
                        .frame(height: 440)
                        .background(WTColor.surface, in: RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(WTColor.hairline))
                    TopologyLegend(model: model)
                    deviceList(graph)
                } else if let error {
                    ErrorCard(title: m("topology.loadFailed"), message: error, retryTitle: model.deviceStrings("state.tryAgain"),
                              helpTitle: model.strings("help.get")) { Task { await load() } }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                }
            }
            .macPane(maxWidth: 1100)
        }
        .navigationTitle(model.mac("sidebar.topology"))
        .task { if graph == nil { await load() } }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticRefresh)) { _ in Task { await load() } }
    }

    private func load() async {
        guard let api = model.pagesAPI else { return }
        loading = true
        defer { loading = false }
        do {
            graph = try await api.topology()
            error = nil
        } catch {
            self.error = ActionState.message(error)
        }
    }

    private func open(_ node: TopologyNode) {
        if let device = model.consoleDevice(id: node.id) ?? model.devices?.peers.value?.first(where: { $0.assignedIp == node.ip && !node.ip.isEmpty }) {
            model.openDevice(device.id)
        }
    }

    private func figures(_ g: TopologyGraph) -> some View {
        let m = model.mac
        let up = g.devices.filter(\.isUp).count
        return Grid(horizontalSpacing: 12) {
            GridRow {
                FigureCard(label: m("topology.devices"), value: m("overview.ofTotal", ["n": "\(up)", "total": "\(g.devices.count)"]),
                           caption: m("topology.online"))
                FigureCard(label: m("topology.direct"), value: "\(g.directLinks.count)", caption: m("topology.directCaption"))
                FigureCard(label: m("topology.clients"), value: "\(g.knownClients.count)", caption: m("topology.clientsCaption"))
            }
        }
    }

    private func deviceList(_ g: TopologyGraph) -> some View {
        let c = model.consoleStrings
        let sorted = g.devices.sorted { ($0.isUp ? 0 : 1, $0.label.lowercased()) < ($1.isUp ? 0 : 1, $1.label.lowercased()) }
        return MacSection(model.mac("topology.list")) {
            ForEach(Array(sorted.enumerated()), id: \.element.id) { i, node in
                if i > 0 { RowDivider(inset: 44) }
                Button { open(node) } label: {
                    HStack(spacing: 10) {
                        NodeBadge(status: node.status, kind: node.kind, size: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(node.label).font(.body.weight(.medium))
                            Text([ltr(node.ip), node.groups.isEmpty ? nil : node.groups.joined(separator: ", ")]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(WTColor.textSecondary)
                        }
                        Spacer()
                        Text(model.mac(TopologyLegend.key(node.status))).font(.caption).foregroundStyle(WTColor.textSecondary)
                        if node.rxBytes + node.txBytes > 0 {
                            Text(c.bytes(node.rxBytes + node.txBytes)).font(.caption).monospacedDigit()
                                .foregroundStyle(WTColor.textSecondary).frame(width: 70, alignment: .trailing)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(hovered == node.id ? Color.accentColor.opacity(0.08) : .clear)
                .onHover { hovered = $0 ? node.id : (hovered == node.id ? nil : hovered) }
            }
        }
    }

    private func ltr(_ s: String) -> String? { s.isEmpty ? nil : model.consoleStrings.ltr(s) }
}

/// A node's status as shape + colour (never colour alone).
struct NodeBadge: View {
    let status: TopologyNode.Status
    let kind: TopologyNode.Kind
    var size: CGFloat = 18

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(status == .offline || status == .inactive ? 0.15 : 0.18))
            Circle().strokeBorder(color, lineWidth: 1.5)
            Image(systemName: symbol).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(color)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    var color: Color {
        switch status {
        case .online: return Viz.good
        case .idle: return Viz.warning
        case .error: return Viz.critical
        case .offline, .inactive, .unknown: return Color.secondary
        }
    }

    private var symbol: String {
        if kind == .router { return "wifi.router" }
        switch status {
        case .online: return "checkmark"
        case .idle: return "pause.fill"
        case .error: return "exclamationmark"
        case .offline, .inactive, .unknown: return "moon.zzz.fill"
        }
    }
}

struct TopologyLegend: View {
    let model: MainWindowModel

    static func key(_ s: TopologyNode.Status) -> String {
        switch s {
        case .online: return "topology.statusOnline"
        case .idle: return "topology.statusIdle"
        case .error: return "topology.statusError"
        default: return "topology.statusOffline"
        }
    }

    var body: some View {
        HStack(spacing: 16) {
            ForEach([TopologyNode.Status.online, .idle, .error, .offline], id: \.self) { s in
                HStack(spacing: 5) {
                    NodeBadge(status: s, kind: .peer, size: 14)
                    Text(model.mac(Self.key(s)))
                }
            }
            HStack(spacing: 5) {
                Capsule().fill(Viz.series1).frame(width: 18, height: 2)
                Text(model.mac("topology.legendDirect"))
            }
            HStack(spacing: 5) {
                Capsule().fill(Color.secondary.opacity(0.4)).frame(width: 18, height: 1)
                Text(model.mac("topology.legendHub"))
            }
        }
        .font(.caption)
        .foregroundStyle(WTColor.textSecondary)
    }
}

/// The radial diagram: hub in the centre, devices on a ring (routers on an
/// inner ring), hub links as hairlines, direct links as 2 pt arcs.
struct TopologyDiagram: View {
    let graph: TopologyGraph
    @Binding var hovered: String?
    let open: (TopologyNode) -> Void

    var body: some View {
        GeometryReader { geo in
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let positions = layout(in: geo.size, center: center)
            ZStack {
                Canvas { ctx, _ in
                    let hubID = graph.hub?.id
                    for node in graph.devices + graph.knownClients {
                        guard let p = positions[node.id] else { continue }
                        var path = Path()
                        // Known clients hang off their router, the rest off the hub.
                        let parent = node.kind == .knownClient
                            ? graph.edges.first { $0.target == node.id && $0.source != hubID }.flatMap { positions[$0.source] }
                            : nil
                        path.move(to: parent ?? hubID.flatMap { positions[$0] } ?? center)
                        path.addLine(to: p)
                        let lit = hovered == nil || hovered == node.id
                        ctx.stroke(path, with: .color(Color.secondary.opacity(lit ? (node.isUp ? 0.35 : 0.15) : 0.08)), lineWidth: 1)
                    }
                    for edge in graph.directLinks {
                        guard let a = positions[edge.source], let b = positions[edge.target] else { continue }
                        var path = Path()
                        path.move(to: a)
                        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                        let pull = CGPoint(x: mid.x + (center.x - mid.x) * 0.35, y: mid.y + (center.y - mid.y) * 0.35)
                        path.addQuadCurve(to: b, control: pull)
                        let lit = hovered == nil || hovered == edge.source || hovered == edge.target
                        ctx.stroke(path, with: .color(Viz.series1.opacity(lit ? (edge.active ? 1 : 0.5) : 0.2)),
                                   style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: edge.active ? [] : [4, 3]))
                    }
                }
                if let hub = graph.hub {
                    hubView(hub).position(positions[hub.id] ?? center)
                } else {
                    hubView(nil).position(center)
                }
                ForEach(graph.devices + graph.knownClients) { node in
                    if let p = positions[node.id] {
                        nodeView(node).position(p)
                    }
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func hubView(_ hub: TopologyNode?) -> some View {
        VStack(spacing: 4) {
            Image(systemName: "server.rack")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Viz.series1))
            Text(hub?.label.isEmpty == false ? hub!.label : "Wantastic").font(.caption.weight(.semibold))
        }
    }

    private func nodeView(_ node: TopologyNode) -> some View {
        let small = node.kind == .knownClient
        return Button { open(node) } label: {
            VStack(spacing: 3) {
                NodeBadge(status: node.status, kind: node.kind, size: small ? 14 : 24)
                if !small || hovered == node.id {
                    Text(node.label)
                        .font(.caption2.weight(hovered == node.id ? .semibold : .regular))
                        .lineLimit(1)
                        .frame(maxWidth: 96)
                        .foregroundStyle(node.isUp ? Color.primary : WTColor.textSecondary)
                }
            }
            .padding(4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? node.id : (hovered == node.id ? nil : hovered) }
        .help([node.label, node.ip].filter { !$0.isEmpty }.joined(separator: " · "))
        .accessibilityLabel(node.label)
    }

    private func layout(in size: CGSize, center: CGPoint) -> [String: CGPoint] {
        var out: [String: CGPoint] = [:]
        if let hub = graph.hub { out[hub.id] = center }
        let radius = min(size.width, size.height) / 2 - 56
        let devices = graph.devices.sorted { ($0.kind == .router ? 0 : 1, $0.label) < ($1.kind == .router ? 0 : 1, $1.label) }
        for (i, node) in devices.enumerated() {
            let angle = Double(i) / Double(max(devices.count, 1)) * 2 * .pi - .pi / 2
            out[node.id] = CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
        }
        // Known clients sit just outside their router when the hub says
        // which one; otherwise on an inner ring.
        let clients = graph.knownClients
        for (i, node) in clients.enumerated() {
            let parent = graph.edges.first { $0.target == node.id && out[$0.source] != nil && $0.source != graph.hub?.id }
                .flatMap { out[$0.source] }
            if let parent {
                let dx = parent.x - center.x, dy = parent.y - center.y
                let len = max(1, (dx * dx + dy * dy).squareRoot())
                let siblings = clients.filter { c in graph.edges.contains { $0.target == c.id && out[$0.source] == parent } }
                let k = siblings.firstIndex(where: { $0.id == node.id }) ?? 0
                let spread = (Double(k) - Double(siblings.count - 1) / 2) * 0.55
                let base = atan2(dy, dx) + .pi / 2 + spread
                _ = len
                out[node.id] = CGPoint(x: parent.x + 58 * cos(base), y: parent.y + 58 * sin(base))
            } else {
                let angle = Double(i) / Double(max(clients.count, 1)) * 2 * .pi
                out[node.id] = CGPoint(x: center.x + radius * 0.55 * cos(angle), y: center.y + radius * 0.55 * sin(angle))
            }
        }
        return out
    }
}

// MARK: - Access control

/// Access control: whether rules are enforced, the rules in order (switch
/// on/off where the viewer may edit), groups, and a test of whether one
/// device can reach another.
struct AccessControlPage: View {
    let model: MainWindowModel
    @State private var settings: ACLSettings?
    @State private var rules: [AccessRule] = []
    @State private var groups: [PeerGroup] = []
    @State private var error: String?
    @State private var loading = false
    @State private var toggleState = ActionState()
    /// A rule switch waiting for confirmation: it changes access across the
    /// whole network at once.
    @State private var confirming: (rule: AccessRule, on: Bool)?

    var body: some View {
        let m = model.mac
        ScrollView {
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                HStack(alignment: .bottom) {
                    PageHeading(title: m("sidebar.access"), subtitle: m("access.subtitle"))
                    Spacer()
                    if loading { ProgressView().controlSize(.small) }
                    Button { Task { await load() } } label: { Label(m("toolbar.refresh"), systemImage: "arrow.clockwise") }
                        .disabled(loading)
                }
                if let settings {
                    enforcement(settings)
                    ReachMatrixCard(model: model, settings: settings)
                    rulesCard(settings)
                    AccessTestCard(model: model)
                    groupsCard
                } else if let error {
                    ErrorCard(title: m("access.loadFailed"), message: error, retryTitle: model.deviceStrings("state.tryAgain"),
                              helpTitle: model.strings("help.get")) { Task { await load() } }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 240)
                }
            }
            .macPane()
        }
        .navigationTitle(model.mac("sidebar.access"))
        .task { if settings == nil { await load() } }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible) {
            if let c = confirming {
                Button(c.on ? m("access.turnOn") : m("access.turnOff"), role: c.on ? nil : .destructive) {
                    confirming = nil
                    setRule(c.rule, c.on)
                }
                Button(model.consoleStrings("common.cancel"), role: .cancel) { confirming = nil }
            }
        } message: {
            Text(m("access.confirmBody"))
        }
    }

    private var confirmTitle: String {
        guard let c = confirming else { return "" }
        let name = c.rule.name.isEmpty ? model.mac("access.unnamed") : c.rule.name
        return model.mac(c.on ? "access.confirmOnTitle" : "access.confirmOffTitle", ["rule": name])
    }

    private func load() async {
        guard let api = model.pagesAPI else { return }
        loading = true
        defer { loading = false }
        do {
            async let s = api.aclSettings()
            async let r = api.rules()
            async let g = api.groups()
            settings = try await s
            rules = try await r
            groups = (try? await g) ?? []
            error = nil
        } catch {
            self.error = ActionState.message(error)
        }
    }

    private func enforcement(_ s: ACLSettings) -> some View {
        let m = model.mac
        let blocksByDefault = s.enforce || rules.contains(where: \.enabled)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: blocksByDefault ? "lock.shield.fill" : "lock.open.fill")
                .font(.title2)
                .foregroundStyle(blocksByDefault ? WTTint.direct.text : WTColor.textSecondary)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(blocksByDefault ? m("access.enforced") : m("access.open")).font(.headline)
                Text(blocksByDefault ? m("access.enforcedDetail") : m("access.openDetail"))
                    .foregroundStyle(WTColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                Text(m("access.carveOut")).font(.caption).foregroundStyle(WTColor.textSecondary)
                if s.overLimit {
                    Label(m("access.overLimit"), systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline).foregroundStyle(Viz.serious)
                }
            }
            Spacer()
        }
        .padding(18)
        .background(WTColor.surface, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(WTColor.hairline))
    }

    private func rulesCard(_ s: ACLSettings) -> some View {
        let m = model.mac
        return MacSection(m("access.rules"), footer: s.canEdit ? m("access.rulesNote") : m("access.readOnly"), accessory: {
            Button(m("access.editInBrowser")) { model.consoleSession().open(.access) }
                .buttonStyle(.link)
                .font(.subheadline)
        }) {
            if rules.isEmpty {
                Text(m("access.noRules")).foregroundStyle(WTColor.textSecondary).padding(14)
            }
            ForEach(Array(rules.enumerated()), id: \.element.id) { i, rule in
                if i > 0 { RowDivider(inset: 44) }
                ruleRow(rule, index: i + 1, canEdit: s.canEdit)
            }
            if toggleState.error != nil {
                ActionFeedback(state: toggleState, help: model.strings("help.get")).padding(14)
            }
        }
    }

    private func ruleRow(_ rule: AccessRule, index: Int, canEdit: Bool) -> some View {
        let m = model.mac
        let from = AccessRule.describe(rule.source, groups: groups, deviceName: deviceName).map { $0 == "*" ? m("access.everyone") : $0 }
        let to = AccessRule.describe(rule.destination, groups: groups, deviceName: deviceName).map { $0 == "*" ? m("access.everyone") : $0 }
        return HStack(alignment: .top, spacing: 10) {
            Text("\(index)").font(.caption.monospacedDigit()).foregroundStyle(WTColor.textSecondary)
                .frame(width: 22, alignment: .trailing).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label(rule.allows ? m("access.allow") : m("access.deny"),
                          systemImage: rule.allows ? "checkmark.circle.fill" : "nosign")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(rule.allows ? WTTint.direct.text : Viz.critical)
                    Text(rule.name.isEmpty ? m("access.unnamed") : rule.name).font(.body.weight(.medium))
                }
                Text(m("access.fromTo", ["from": from.joined(separator: ", "), "to": to.joined(separator: ", ")]))
                    .font(.subheadline).foregroundStyle(WTColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(rule.protocolText ?? m("access.anyTraffic")).font(.caption.monospaced()).foregroundStyle(WTColor.textSecondary)
            }
            Spacer()
            let title = rule.name.isEmpty ? m("access.unnamed") : rule.name
            // Asks first: a rule switch changes access network-wide.
            Toggle(title, isOn: Binding(get: { rule.enabled }, set: { on in confirming = (rule, on) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!canEdit || toggleState.busy)
                .help(rule.enabled ? m("access.on") : m("access.off"))
                .accessibilityLabel(title)
                .accessibilityValue(rule.enabled ? m("access.on") : m("access.off"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .opacity(rule.enabled ? 1 : 0.6)
    }

    private func setRule(_ rule: AccessRule, _ on: Bool) {
        guard let i = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[i].enabled = on
        Task {
            await toggleState.run(nil) {
                guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                try await api.setRule(id: rule.id, enabled: on)
            }
            if toggleState.error != nil, let j = rules.firstIndex(where: { $0.id == rule.id }) {
                rules[j].enabled = !on
            }
        }
    }

    private func deviceName(_ id: String) -> String? {
        model.consoleDevice(id: id)?.displayName
    }

    @ViewBuilder private var groupsCard: some View {
        if !groups.isEmpty {
            MacSection(model.mac("access.groups")) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { i, g in
                    if i > 0 { RowDivider() }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(g.title).font(.body.weight(.medium))
                            if !g.description.isEmpty {
                                Text(g.description).font(.caption).foregroundStyle(WTColor.textSecondary)
                            }
                        }
                        Spacer()
                        Text(model.mac("access.groupCount", ["n": "\(g.peerIds.count)"]))
                            .font(.subheadline).foregroundStyle(WTColor.textSecondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                }
            }
        }
    }
}

/// "Can this device reach that one?" (`CheckTenantAccess`).
struct AccessTestCard: View {
    let model: MainWindowModel
    @State private var source = ""
    @State private var destination = ""
    @State private var proto = 0
    @State private var port = ""
    @State private var result: AccessCheck?
    @State private var state = ActionState()

    var body: some View {
        let m = model.mac
        let devices = (model.devices?.peers.value ?? []).sorted { $0.sortName < $1.sortName }
        MacSection(m("access.test"), footer: m("access.testNote")) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Picker(m("access.testFrom"), selection: $source) {
                        Text(m("access.pick")).tag("")
                        ForEach(devices) { Text($0.displayName).tag($0.id) }
                    }
                    Picker(m("access.testTo"), selection: $destination) {
                        Text(m("access.pick")).tag("")
                        ForEach(devices) { Text($0.displayName).tag($0.id) }
                    }
                }
                HStack(spacing: 10) {
                    Picker(m("access.protocol"), selection: $proto) {
                        Text(m("access.anyTraffic")).tag(0)
                        Text("TCP").tag(6)
                        Text("UDP").tag(17)
                        Text("ICMP").tag(1)
                    }
                    .frame(maxWidth: 220)
                    TextField(m("access.port"), text: $port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .disabled(proto != 6 && proto != 17)
                    Spacer()
                    if state.busy { ProgressView().controlSize(.small) }
                    Button(m("access.check")) { check() }
                        .buttonStyle(.borderedProminent)
                        .disabled(source.isEmpty || destination.isEmpty || source == destination || state.busy)
                }
                if let result {
                    HStack(spacing: 8) {
                        Image(systemName: result.allowed ? "checkmark.circle.fill" : "nosign")
                            .foregroundStyle(result.allowed ? WTTint.direct.text : Viz.critical)
                        Text(result.allowed ? m("access.reachable") : m("access.blocked")).font(.headline)
                        Text(reason(result)).foregroundStyle(WTColor.textSecondary)
                    }
                    .transition(.opacity)
                }
                ActionFeedback(state: state, help: model.strings("help.get"))
            }
            .padding(14)
        }
        .onChange(of: [source, destination]) { _, _ in result = nil }
    }

    private func reason(_ r: AccessCheck) -> String {
        let m = model.mac
        switch r.reason {
        case "carve_out": return m("access.reasonCarveOut")
        case "rule": return m("access.reasonRule", ["rule": r.matchedRuleName.isEmpty ? "—" : r.matchedRuleName])
        case "default_allow": return m("access.reasonDefaultAllow")
        case "default_deny": return m("access.reasonDefaultDeny")
        default: return r.reason
        }
    }

    private func check() {
        Task {
            await state.run(nil) {
                guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                let r = try await api.checkAccess(from: source, to: destination, protocolNumber: proto,
                                                  port: (proto == 6 || proto == 17) ? port : "")
                withAnimation(.easeOut(duration: 0.15)) { result = r }
            }
        }
    }
}
#endif
