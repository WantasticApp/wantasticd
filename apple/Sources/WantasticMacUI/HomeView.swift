#if os(macOS)
import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticControl
import WantasticDevicePages
import WantasticKit
import WantasticTray

/// Home (MAC_MAIN_WINDOW.md section 4.1): the iOS Home's models with Mac
/// views: hero, four tiles, one attention card, This Mac, Sharing, recent
/// peers.
struct MacHomeView: View {
    let model: MainWindowModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let home = model.home
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                    HeroCard(model: model, home: home)
                    TileGrid(model: model, oneRow: geo.size.width - 2 * MacScale.margin >= 620)
                    if let attention = model.attention {
                        AttentionCard(model: model, item: attention)
                            .transition(.opacity)
                    }
                    if geo.size.width >= 760 {
                        HStack(alignment: .top, spacing: MacScale.sectionGap) {
                            ThisMacSection(model: model, home: home)
                            SharingSection(model: model, home: home)
                        }
                    } else {
                        ThisMacSection(model: model, home: home)
                        SharingSection(model: model, home: home)
                    }
                    RecentPeersSection(model: model)
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.attention)
                .macPane()
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: model.controller.tunnelStatus.isUp) {
            // Home's latency: one gateway round trip every 5 s while Home shows.
            while !Task.isCancelled {
                await model.probeGateway()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .task { await model.refreshHomeDevices() }
    }
}

// MARK: - Hero

struct HeroCard: View {
    let model: MainWindowModel
    let home: HomeViewState

    var body: some View {
        let hero = home.hero
        let on = hero.isOn && !hero.busy
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: hero.symbol)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(on ? Color.white : WTTint.exitOff.text)
                    .accessibilityHidden(true)
                Text(title(hero))
                    .font(.title2.bold())
                    .foregroundStyle(on ? Color.white : Color.primary)
                Text(caption(home))
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(on ? Color.white.opacity(0.9) : WTColor.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            power(hero)
        }
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: MacScale.heroHeight, alignment: .leading)
        .background {
            let shape = WTRadius.rect(MacScale.cardRadius)
            if on {
                shape.fill(tint(hero).gradient)
            } else {
                shape.fill(WTColor.surface).overlay(shape.strokeBorder(WTColor.hairline))
            }
        }
        .help(hero.status)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hero")
    }

    private func tint(_ hero: HomeHero) -> WTTint {
        switch hero.tone {
        case .warning: return .heroWarn
        case .progress: return .heroBusy
        default: return .heroOn
        }
    }

    @ViewBuilder private func power(_ hero: HomeHero) -> some View {
        if hero.isOn || hero.busy {
            Button {
                Task { await model.toggleTunnel() }
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: MacScale.powerControl, height: MacScale.powerControl)
                    .wtGlassOnColour(Circle(), base: tint(hero).bottom, interactive: true)
            }
            .buttonStyle(.plain)
            .disabled(hero.busy)
            .accessibilityLabel(model.mac("toolbar.vpn"))
            .accessibilityValue(hero.status)
            .accessibilityIdentifier("heroPower")
        } else {
            Button {
                Task { await model.toggleTunnel() }
            } label: {
                Label(model.mac("home.connect"), systemImage: "power")
                    .frame(minHeight: 22)
                    .padding(.horizontal, 6)
            }
            .controlSize(.large)
            .wtProminentButton()
            .disabled(!hero.enabled || !model.isSignedIn)
            .accessibilityIdentifier("heroConnect")
        }
    }

    private func title(_ hero: HomeHero) -> String {
        if hero.busy || hero.tone == .progress { return hero.status }
        switch hero.state {
        case .connected, .exitActive: return model.mac("status.connected")
        case .noInternet: return model.mac("status.noInternet")
        case .disconnected, .daemonDown: return model.mac("status.notConnected")
        case .notSignedIn: return hero.status
        }
    }

    private func caption(_ home: HomeViewState) -> String {
        let hero = home.hero
        let none = model.strings("home.none")
        let latency = home.latency == none ? nil : home.latency
        if hero.state == .exitActive, !hero.busy {
            return [model.strings("home.hero.via", ["name": home.exitValue]), latency].compactMap { $0 }.joined(separator: " · ")
        }
        if hero.isOn && !hero.busy {
            let ip = home.vpnIP == none ? nil : model.strings.ltr(home.vpnIP)
            return [model.activeAccountName, ip, latency].compactMap { $0 }.joined(separator: " · ")
        }
        return model.activeAccountName ?? ""
    }
}

// MARK: - Tiles

struct TileGrid: View {
    let model: MainWindowModel
    let oneRow: Bool

    var body: some View {
        let t = model.tiles
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            if oneRow {
                GridRow { tile(t.direct, t); tile(t.relayed, t); tile(t.exit, t); tile(t.devices, t) }
            } else {
                GridRow { tile(t.direct, t); tile(t.relayed, t) }
                GridRow { tile(t.exit, t); tile(t.devices, t) }
            }
        }
    }

    private func tile(_ tile: HomeTile, _ all: HomeTiles) -> some View {
        let hasCaption = all.all.contains { $0.caption != nil }
        let symbol: String
        let tint: WTTint
        let id: String
        switch tile.kind {
        case .direct: (symbol, tint, id) = ("arrow.left.arrow.right", tile.active ? .direct : .exitOff, "tileDirect")
        case .relayed: (symbol, tint, id) = ("server.rack", tile.active ? .relay : .exitOff, "tileRelayed")
        case .exit: (symbol, tint, id) = ("arrow.up.forward.circle", tile.active ? .exit : .exitOff, "exitNodeRow")
        case .devices: (symbol, tint, id) = ("laptopcomputer.and.iphone", .devices, "tileDevices")
        }
        return Button {
            switch tile.kind {
            case .direct: model.showPeers(filter: .direct)
            case .relayed: model.showPeers(filter: .relayed)
            case .exit: model.showExitSheet = true
            case .devices: model.selection = .devices
            }
        } label: {
            WTSummaryTile(symbol: symbol, value: tile.value, label: tile.label, caption: tile.caption, tint: tint,
                          minHeight: hasCaption ? MacScale.tileMinHeightCaption : MacScale.tileMinHeight)
        }
        .buttonStyle(WTTileButtonStyle())
        .focusable()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tile.accessibilityLabel(model.strings))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Attention

struct AttentionCard: View {
    let model: MainWindowModel
    let item: HomeAttention

    var body: some View {
        let s = model.strings
        let help = s("help.get")
        switch item {
        case .allowVPN:
            WTAttentionCard(symbol: "lock.shield.fill", tint: .exit, title: s("home.attention.allowTitle"),
                            message: model.mac("home.allowBodyMac"), buttonTitle: s("home.allow"),
                            buttonIdentifier: "allowVPN", prominent: true, helpTitle: help) {
                Task { await model.connect() }
            }
        case .error(let message, let canRetry):
            WTAttentionCard(symbol: "exclamationmark.triangle.fill", tint: .danger, title: s("home.attention.errorTitle"),
                            message: message, buttonTitle: canRetry ? s("home.attention.retry") : nil,
                            buttonIdentifier: "retryLast", helpTitle: help, dismissLabel: s("home.attention.dismiss"),
                            action: { Task { await model.retryLastFailed() } },
                            dismiss: { model.errorMessage = nil })
        case .noInternet:
            WTAttentionCard(symbol: "wifi.exclamationmark", tint: .heroWarn, title: s("home.attention.noInternetTitle"),
                            message: s("home.attention.noInternetBody"), helpTitle: help)
        case .exitDown(let name):
            WTAttentionCard(symbol: "exclamationmark.triangle.fill", tint: .heroWarn, title: s("home.attention.exitDownTitle"),
                            message: s("home.attention.exitDownBody", ["name": name]),
                            buttonTitle: s("home.attention.exitDownAction"), buttonIdentifier: "chooseAnotherExit",
                            helpTitle: help) {
                model.showExitSheet = true
            }
        case .consoleSignIn:
            WTAttentionCard(symbol: "rectangle.3.group.fill", tint: .relay, title: s("home.attention.consoleTitle"),
                            message: s("home.attention.consoleBody"), buttonTitle: s("home.attention.consoleAction"),
                            buttonIdentifier: "consoleSignIn", helpTitle: help, dismissLabel: s("home.attention.dismiss"),
                            action: { model.selection = .overview }, dismiss: { model.consoleCardDismissed = true })
        }
    }
}

// MARK: - This Mac and Sharing

struct ThisMacSection: View {
    let model: MainWindowModel
    let home: HomeViewState

    var body: some View {
        let s = model.strings
        let st = model.controller.status
        let up = model.controller.tunnelStatus.isUp
        MacSection(model.mac("home.thisMac")) {
            ValueRow(label: s("home.vpnIP"), value: up ? home.vpnIP : "—", mono: true, copyable: up,
                     symbol: "number", tint: .exit)
            RowDivider(inset: 48)
            ValueRow(label: s("home.latency"), value: up ? home.latency : "—", symbol: "clock", tint: .relay)
            RowDivider(inset: 48)
            ValueRow(label: s("home.traffic"), value: up ? home.traffic : "—", symbol: "arrow.up.arrow.down",
                     tint: .direct)
            RowDivider(inset: 48)
            ValueRow(label: model.mac("home.server"), value: up ? (st?.serverEndpoint ?? "—") : "—", mono: true,
                     copyable: up, symbol: "server.rack", tint: .devices)
            RowDivider(inset: 48)
            ValueRow(label: model.mac("home.publicKey"), value: (st?.pubKey).flatMap { $0.isEmpty ? nil : $0 } ?? "—",
                     mono: true, copyable: true, symbol: "key", tint: .exitOff)
        }
        .frame(maxWidth: .infinity)
    }
}

struct SharingSection: View {
    let model: MainWindowModel
    let home: HomeViewState

    var body: some View {
        let up = model.controller.tunnelStatus.isUp
        VStack(alignment: .leading, spacing: 6) {
            MacSection(model.mac("home.sharing")) {
                toggleRow(home.localAccess, symbol: "house", tint: .direct, id: "localToggle") { on in
                    Task { await model.setLocalAccess(on) }
                }
                RowDivider(inset: 48)
                toggleRow(home.offer, symbol: "arrow.up.forward.circle", tint: .exit, id: "offerToggle") { on in
                    Task { await model.setExitOffer(on) }
                }
            }
            Text(up ? model.mac("home.offerFooterMac") : model.mac("home.connectToChange"))
                .font(.footnote)
                .foregroundStyle(WTColor.textSecondary)
                .padding(.horizontal, 4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private func toggleRow(_ t: HomeToggle, symbol: String, tint: WTTint, id: String,
                           set: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 10) {
            WTIconCircle(symbol, tint: tint, size: MacScale.rowIcon)
            Text(t.title)
            Spacer()
            if t.pending { ProgressView().controlSize(.small) }
            Toggle("", isOn: Binding(get: { t.isOn }, set: set))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!t.enabled || t.pending)
                .accessibilityLabel(t.title)
                .accessibilityIdentifier(id)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

// MARK: - Recent peers

struct RecentPeersSection: View {
    let model: MainWindowModel

    var body: some View {
        let recent = HomeSearch.recentPeers(model.peers, limit: 5)
        if model.controller.tunnelStatus.isUp && !recent.isEmpty {
            MacSection(model.mac("home.recent")) {
                Button(model.mac("home.showAll")) { model.showPeers(filter: .all) }
                    .buttonStyle(.link)
            } content: {
                ForEach(Array(recent.enumerated()), id: \.element.publicKey) { i, p in
                    if i > 0 { RowDivider(inset: 48) }
                    HStack {
                        Button { model.openPeer(p.publicKey) } label: {
                            PeerLine(model: model, peer: p).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if let best = model.endpoints(publicKey: p.publicKey).first {
                            RemoteButton(model: model, kind: best.kind, name: PeerList.displayName(p),
                                         publicKey: p.publicKey, address: p.assignedIP, port: best.port,
                                         nla: best.requiresNLA, online: true, compact: false)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
            }
        }
    }
}

/// A peer's two-line label (icon, name, "IP · Path · handshake", ping).
struct PeerLine: View {
    let model: MainWindowModel
    let peer: PeerInfo

    var body: some View {
        let s = model.strings
        let badge = PeerBadge.of(peer, lastPing: model.pingResults[peer.assignedIP])
        HStack(spacing: 10) {
            WTIconCircle(badge.symbol, tint: badgeTint(badge), size: MacScale.rowIcon)
            VStack(alignment: .leading, spacing: 2) {
                Text(PeerList.displayName(peer)).font(.body.weight(.medium))
                Text([s.ltr(peer.assignedIP), s(badge.titleKey), PeerList.handshakeAge(peer, s)]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(WTColor.textSecondary)
            }
            Spacer()
            if let ping = PeerList.pingText(model.pingResults[peer.assignedIP], s) {
                Text(ping).font(.subheadline.monospacedDigit()).foregroundStyle(WTColor.textSecondary)
            }
        }
    }
}

func badgeTint(_ badge: PeerBadge) -> WTTint {
    switch badge {
    case .direct: return .direct
    case .relay, .relayTCP: return .relay
    case .connecting: return .heroBusy
    }
}

// MARK: - Exit node sheet (iOS section 4.3)

struct ExitSheet: View {
    let model: MainWindowModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let picker = model.exitPicker
        let rows = picker.rows.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.ip.contains(query)
        }
        let fastest = picker.rows.filter(\.enabled)
            .min { (model.pingResults[$0.ip]?.avgMs ?? .infinity) < (model.pingResults[$1.ip]?.avgMs ?? .infinity) }
        VStack(spacing: 0) {
            HStack {
                Text(model.mac("home.exitTitle")).font(.title3.bold())
                Spacer()
                Button(model.deviceStrings("common.done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
            TextField(model.mac("home.exitSearch"), text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 16)
            List {
                Button {
                    Task { await model.stopUsingExit() }
                } label: {
                    HStack {
                        Text(model.strings("home.exitNone"))
                        Spacer()
                        if picker.noneChecked { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                }
                .buttonStyle(.plain)
                .disabled(!picker.noneEnabled)
                .accessibilityIdentifier("exit-none")
                ForEach(rows) { row in
                    Button {
                        Task { await model.useExit(ip: row.ip, name: row.name) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(row.name)
                                    if row.ip == fastest?.ip, model.pingResults[row.ip] != nil {
                                        WTStatusCapsule(model.mac("home.fastest"), tint: .direct)
                                    }
                                }
                                Text(row.detail).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                            }
                            Spacer()
                            if row.pending { ProgressView().controlSize(.small) }
                            if row.checked { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!row.enabled)
                    .accessibilityIdentifier("exit-\(row.ip)")
                }
            }
            if let message = picker.message {
                HStack {
                    Text(message).font(.footnote).foregroundStyle(WTColor.textSecondary)
                    Spacer()
                    WTGetHelpButton(model.strings("help.get"))
                }
                .padding(12)
            }
        }
        .frame(width: 480, height: 520)
        .task { await model.ping(ip: nil, count: 1) }
    }
}
#endif
