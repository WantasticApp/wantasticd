import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticControl
import WantasticTray

/// Home (ios/UI_REDESIGN.md section 4): status first, then the network,
/// then controls. A glass top bar with no title, the hero connection tile,
/// four summary tiles, at most one attention card, then This iPhone,
/// Sharing and a few peers. One column, limited to a readable width on iPad.
struct HomeView: View {
    @Bindable var model: AppModel
    @Environment(\.designScale) private var scale
    @Environment(\.reducedMotion) private var reduced
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage("home.consoleCardDismissed", store: HomeView.defaults) private var consoleCardDismissed = false

    /// Home's own settings; UI tests keep theirs apart (and fresh each launch).
    static var defaults: UserDefaults {
        #if DEBUG
        if let store = UITestFixture.defaults { return store }
        #endif
        return .standard
    }
    @State private var showExit = false
    @State private var showSearch = false
    @State private var heroScrolledAway = false
    @State private var shareText: SharedDiagnostics?
    @State private var buildingDiagnostics = false

    private var s: IOSStrings { model.strings }

    var body: some View {
        let home = model.home
        let attention = attention(home)
        ScrollViewReader { proxy in
            List {
                Section {
                    HeroTile(hero: home.hero, title: heroTitle(home), caption: heroCaption(home), strings: s,
                             prominent: attention != .allowVPN) {
                        Task { await model.toggleTunnel() }
                    }
                    .id("hero")
                    .clearRow(bottom: WTSpace.m)
                    tiles
                        .clearRow(bottom: attention == nil ? WTSpace.xs : WTSpace.m)
                    if let attention {
                        card(attention)
                            .clearRow(bottom: WTSpace.xs)
                            .transition(reduced ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                }
                thisDevice(home)
                sharing(home)
                peers
            }
            .listStyle(.insetGrouped)
            .denseList()
            .contentMargins(.top, WTSpace.s, for: .scrollContent)
            .animation(Motion.spring(reduced), value: attention)
            .modifier(HeroScrollTracking(threshold: scale.heroTileHeight - 20, scrolledAway: $heroScrolledAway))
            .modifier(SoftTopEdge())
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
            .navigationTitle(s("home.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar(home, proxy: proxy) }
        }
        .refreshable {
            await model.controller.refresh()
            await model.refreshHomeDevices(force: true)
        }
        .task(id: model.controller.tunnelStatus.isUp) {
            // The gateway round trip every 5 s while Home shows a connected tunnel.
            while !Task.isCancelled, model.controller.tunnelStatus.isUp {
                await model.probeGateway()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        // The console session opens with Home (as the Console tab would), so
        // the Devices tile and the sign-in card know where it stands.
        .task { await model.consoleSession().start() }
        .task(id: model.console?.phase) { await model.refreshHomeDevices() }
        .task(id: model.controller.tunnelStatus.isUp) { await model.refreshAccounts() }
        .onChange(of: attention) { old, new in
            guard let new, new != old, new.announces else { return }
            model.play(.warning)
            AccessibilityNotification.Announcement(attentionTitle(new)).post()
        }
        .sheet(isPresented: $showExit) { ExitNodeSheet(model: model) }
        .sheet(isPresented: $showSearch) { SearchSheet(model: model) }
        .sheet(item: $shareText) { item in
            ActivityView(items: [item.fileURL]).presentationDetents([.medium, .large]).ignoresSafeArea()
        }
    }

    // MARK: Top bar

    @ToolbarContentBuilder
    private func toolbar(_ home: HomeViewState, proxy: ScrollViewProxy) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { accountMenu(home) }
        ToolbarItem(placement: .principal) {
            if heroScrolledAway {
                Button {
                    withAnimation(Motion.spring(reduced)) { proxy.scrollTo("hero", anchor: .top) }
                } label: {
                    HStack(spacing: 6) {
                        StateDot(hero: home.hero)
                        Text(heroTitle(home)).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                    .padding(.horizontal, WTSpace.m)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(home.hero.status)
                .transition(.opacity)
            } else {
                Text(verbatim: "").accessibilityHidden(true)
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                showSearch = true
            } label: {
                Label(s("search.title"), systemImage: "magnifyingglass")
            }
            .accessibilityIdentifier("homeSearch")
            moreMenu(home)
        }
    }

    private func accountMenu(_ home: HomeViewState) -> some View {
        let up = model.controller.tunnelStatus.isUp
        let name = model.activeAccountName ?? s("home.account.label")
        return Menu {
            if up && !model.controller.accounts.isEmpty {
                ForEach(model.controller.accounts) { account in
                    Button {
                        if !account.active { Task { await model.useAccount(account.id) } }
                    } label: {
                        if account.active {
                            Label(account.name.isEmpty ? account.id : account.name, systemImage: "checkmark")
                        } else {
                            Text(account.name.isEmpty ? account.id : account.name)
                        }
                    }
                }
                Button(s("settings.addAccount"), systemImage: "plus") { Task { await model.addAccount() } }
            } else {
                Button {} label: { Label(name, systemImage: "checkmark") }.disabled(true)
                Text(s("home.account.connectToSwitch"))
            }
            Divider()
            Button(s("home.account.manage"), systemImage: "person.2") { model.selectedTab = .settings }
        } label: {
            HStack(spacing: 6) {
                StateDot(hero: home.hero)
                Text(name).font(.subheadline.weight(.semibold)).lineLimit(1).frame(maxWidth: 140)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(s("a11y.accountStatus", ["name": name, "status": home.hero.status]))
        .accessibilityIdentifier("accountMenu")
        .sensoryFeedback(.selection, trigger: model.activeAccountName)
    }

    private func moreMenu(_ home: HomeViewState) -> some View {
        let up = model.controller.tunnelStatus.isUp
        return Menu {
            Button(s("home.copyVPNAddress"), systemImage: "doc.on.doc") { Clipboard.copy(home.vpnIP) }
                .disabled(!up)
            Button(s("peers.pingAll"), systemImage: "wave.3.right") {
                Task { await model.ping(ip: nil, count: 3, userStarted: true) }
            }
            .disabled(!up || model.pinging.contains("*"))
            .accessibilityIdentifier("homePingAll")
            Button(s("settings.shareDiagnostics"), systemImage: "square.and.arrow.up") {
                Task {
                    buildingDiagnostics = true
                    let text = await model.diagnostics()
                    buildingDiagnostics = false
                    shareText = SharedDiagnostics(text: text)
                }
            }
            .disabled(buildingDiagnostics)
        } label: {
            Label(s("home.more"), systemImage: "ellipsis")
        }
        .accessibilityIdentifier("homeMore")
    }

    // MARK: Hero

    private func heroTitle(_ home: HomeViewState) -> String {
        let hero = home.hero
        if hero.busy || hero.tone == .progress { return hero.status }
        switch hero.state {
        case .connected, .exitActive: return clean(s.tray("header.connected"))
        case .noInternet: return s("home.attention.noInternetTitle")
        case .disconnected, .daemonDown: return s("home.hero.notConnected")
        case .notSignedIn: return hero.status
        }
    }

    private func heroCaption(_ home: HomeViewState) -> String {
        let hero = home.hero
        let account = model.activeAccountName
        let none = s("home.none")
        let latency = home.latency == none ? nil : home.latency
        if hero.state == .exitActive, !hero.busy {
            return [s("home.hero.via", ["name": home.exitValue]), latency].compactMap { $0 }.joined(separator: " · ")
        }
        if hero.isOn && !hero.busy {
            let ip = home.vpnIP == none ? nil : s.ltr(home.vpnIP)
            return [account, ip, latency].compactMap { $0 }.joined(separator: " · ")
        }
        return account ?? ""
    }

    private func clean(_ text: String) -> String {
        String(text.drop(while: { "●○ ".contains($0) }))
    }

    // MARK: Tiles

    private var tiles: some View {
        let t = HomeTiles.derive(status: model.controller.status, tunnelRunning: model.controller.tunnelStatus.isUp,
                                 consoleSignedIn: model.console?.phase != .signedOut, devices: model.homeDevices,
                                 strings: s)
        let oneRow = sizeClass == .regular || verticalSizeClass == .compact
        return Grid(horizontalSpacing: WTSpace.m, verticalSpacing: WTSpace.m) {
            if oneRow {
                GridRow { tile(t.direct, t); tile(t.relayed, t); tile(t.exit, t); tile(t.devices, t) }
            } else {
                GridRow { tile(t.direct, t); tile(t.relayed, t) }
                GridRow { tile(t.exit, t); tile(t.devices, t) }
            }
        }
        .animation(Motion.counter(reduced), value: t)
    }

    private func tile(_ tile: HomeTile, _ all: HomeTiles) -> some View {
        let hasCaption = all.all.contains { $0.caption != nil }
        let symbol: String
        let tint: WTTint
        let id: String
        switch tile.kind {
        // Without live data (disconnected) the path tiles dim, as the exit
        // tile does when no exit node is in use.
        case .direct: (symbol, tint, id) = ("arrow.left.arrow.right", tile.active ? .direct : .exitOff, "tileDirect")
        case .relayed: (symbol, tint, id) = ("server.rack", tile.active ? .relay : .exitOff, "tileRelayed")
        case .exit: (symbol, tint, id) = ("arrow.up.forward.circle", tile.active ? .exit : .exitOff, "exitNodeRow")
        case .devices: (symbol, tint, id) = ("laptopcomputer.and.iphone", .devices, "tileDevices")
        }
        return Button {
            tap(tile.kind)
        } label: {
            WTSummaryTile(symbol: symbol, value: tile.value, label: tile.label, caption: tile.caption, tint: tint,
                          minHeight: scale.tileMinHeight(caption: hasCaption), reduced: reduced)
        }
        .buttonStyle(WTTileButtonStyle(reduced: reduced))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tile.accessibilityLabel(s))
        .accessibilityHint(s("a11y.tileHint", ["label": tile.label]))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(id)
    }

    private func tap(_ kind: HomeTile.Kind) {
        switch kind {
        case .direct: model.showPeers(filter: .direct)
        case .relayed: model.showPeers(filter: .relayed)
        case .exit: showExit = true
        case .devices: model.openConsole(.devices)
        }
    }

    // MARK: Attention

    private func attention(_ home: HomeViewState) -> HomeAttention? {
        let up = model.controller.tunnelStatus.isUp
        let exitDown = HomeAttention.exitDown(status: model.controller.status, picker: model.exitPicker,
                                              pings: model.pingResults, tunnelRunning: up)
        return HomeAttention.pick(showsAllowBanner: home.showsAllowBanner,
                                  configurationInvalid: model.controller.tunnelStatus == .invalid,
                                  errorMessage: model.errorMessage, canRetry: model.lastFailed != nil,
                                  trayState: home.hero.state, exitDown: exitDown,
                                  consoleSignedOut: model.console?.phase == .signedOut && model.isSignedIn,
                                  consoleCardDismissed: consoleCardDismissed)
    }

    private func attentionTitle(_ item: HomeAttention) -> String {
        switch item {
        case .allowVPN: return s("home.attention.allowTitle")
        case .error: return s("home.attention.errorTitle")
        case .noInternet: return s("home.attention.noInternetTitle")
        case .exitDown: return s("home.attention.exitDownTitle")
        case .consoleSignIn: return s("home.attention.consoleTitle")
        }
    }

    @ViewBuilder private func card(_ item: HomeAttention) -> some View {
        let title = attentionTitle(item)
        let help = s("help.get")
        switch item {
        case .allowVPN:
            WTAttentionCard(symbol: "lock.shield.fill", tint: .exit, title: title,
                            message: s("home.attention.allowBody"), buttonTitle: s("home.allow"),
                            buttonIdentifier: "allowVPN", prominent: true, helpTitle: help) {
                Task { await model.connect() }
            }
        case .error(let message, let canRetry):
            WTAttentionCard(symbol: "exclamationmark.triangle.fill", tint: .danger, title: title, message: message,
                            buttonTitle: canRetry ? s("home.attention.retry") : nil, buttonIdentifier: "retryLast",
                            helpTitle: help,
                            dismissLabel: s("home.attention.dismiss"),
                            action: { Task { await model.retryLastFailed() } },
                            dismiss: { model.errorMessage = nil })
        case .noInternet:
            WTAttentionCard(symbol: "wifi.exclamationmark", tint: .heroWarn, title: title,
                            message: s("home.attention.noInternetBody"), helpTitle: help)
        case .exitDown(let name):
            WTAttentionCard(symbol: "exclamationmark.triangle.fill", tint: .heroWarn, title: title,
                            message: s("home.attention.exitDownBody", ["name": name]),
                            buttonTitle: s("home.attention.exitDownAction"), buttonIdentifier: "chooseAnotherExit",
                            helpTitle: help) {
                showExit = true
            }
        case .consoleSignIn:
            WTAttentionCard(symbol: "rectangle.3.group.fill", tint: .relay, title: title,
                            message: s("home.attention.consoleBody"), buttonTitle: s("home.attention.consoleAction"),
                            buttonIdentifier: "consoleSignIn", helpTitle: help, dismissLabel: s("home.attention.dismiss"),
                            action: { model.openConsole() }, dismiss: { consoleCardDismissed = true })
        }
    }

    // MARK: Sections

    private func thisDevice(_ home: HomeViewState) -> some View {
        Section {
            CopyableRow(title: s("home.vpnIP"), value: home.vpnIP, display: s.ltr(home.vpnIP), copyTitle: s("common.copy"),
                        icon: ("number", .exit))
                .accessibilityIdentifier("vpnAddressRow")
                .denseRow()
            CounterRow(title: s("home.latency"), value: home.latency, icon: ("stopwatch", .exit))
                .denseRow()
            CounterRow(title: s("home.traffic"), value: home.traffic, icon: ("arrow.up.arrow.down", .exit))
                .denseRow()
        } header: {
            Text(s("home.thisDevice"))
        }
    }

    @ViewBuilder private func sharing(_ home: HomeViewState) -> some View {
        Section {
            PendingToggle(toggle: home.localAccess, workingLabel: s("common.working"), icon: ("house.fill", .direct)) { on in
                Task { await model.setLocalAccess(on) }
            }
            .switchIdentifier("localToggle")
            .denseRow()
        } header: {
            Text(s("home.sharing"))
        } footer: {
            Text(home.localAccess.footer)
        }
        Section {
            PendingToggle(toggle: home.offer, workingLabel: s("common.working"),
                          icon: ("arrow.up.forward.circle.fill", .exit)) { on in
                Task { await model.setExitOffer(on) }
            }
            .switchIdentifier("offerToggle")
            .denseRow()
        } footer: {
            Text(home.offer.footer)
        }
    }

    @ViewBuilder private var peers: some View {
        let recent = HomeSearch.recentPeers(model.controller.status?.peers ?? [])
        if model.controller.tunnelStatus.isUp, !recent.isEmpty {
            Section {
                ForEach(recent, id: \.publicKey) { peer in
                    Button {
                        model.openPeer(peer.publicKey)
                    } label: {
                        PeerRow(peer: peer, ping: model.pingResults[peer.assignedIP], strings: s,
                                idle: !PeerList.isActive(peer, now: Date()))
                    }
                    .buttonStyle(.plain)
                    .denseRow()
                }
                Button {
                    model.showPeers(filter: .all)
                } label: {
                    HStack {
                        Text(s("home.showAllPeers")).foregroundStyle(WTColor.accent)
                        Spacer()
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("showAllPeers")
                .denseRow()
            } header: {
                Text(s("home.peers"))
            }
        }
    }
}

// MARK: - Hero tile

/// The hero connection tile (section 4.1.2): the state's symbol, title and
/// caption on the leading side (one static element), and the power control
/// trailing, which is the only thing here that changes the VPN.
struct HeroTile: View {
    let hero: HomeHero
    let title: String
    let caption: String
    let strings: IOSStrings
    /// False while the "Allow" card shows (one prominent button per screen).
    let prominent: Bool
    let action: () -> Void
    @Environment(\.designScale) private var scale
    @Environment(\.reducedMotion) private var reduced
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var isOff: Bool { hero.tone == .off && !hero.busy }

    private var tint: WTTint {
        switch hero.tone {
        case .on: return .heroOn
        case .warning: return .heroWarn
        case .progress: return .heroBusy
        case .off: return hero.busy ? .heroBusy : .heroOn
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: WTSpace.m) {
            VStack(alignment: .leading, spacing: 2) {
                stateSymbol
                Spacer(minLength: WTSpace.s)
                Text(title)
                    .font(WTType.heroTitle)
                    .foregroundStyle(isOff ? Color.primary : .white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .contentTransition(.opacity)
                if !caption.isEmpty {
                    Text(caption)
                        .font(WTType.heroCaption)
                        .foregroundStyle(isOff ? WTColor.textSecondary : .white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .contentTransition(reduced ? .opacity : .numericText())
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            PowerControl(hero: hero, strings: strings, prominent: prominent, base: tint.bottom, action: action)
        }
        .padding(WTSpace.l)
        .frame(height: scale.heroTileHeight)
        .background { background }
        .animation(Motion.spring(reduced), value: hero.tone)
        .animation(Motion.spring(reduced), value: isOff)
        .animation(Motion.counter(reduced), value: caption)
    }

    @ViewBuilder private var background: some View {
        let shape = WTRadius.rect(WTRadius.hero)
        if isOff {
            shape.fill(WTColor.surface)
                .overlay { if scheme == .dark || contrast == .increased { shape.strokeBorder(WTColor.hairline) } }
        } else {
            Color.clear.wtTileBackground(tint, radius: WTRadius.hero)
        }
    }

    private var stateSymbol: some View {
        Image(systemName: hero.busy && hero.tone != .warning ? "arrow.triangle.2.circlepath" : hero.symbol)
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(isOff ? WTColor.textSecondary : .white)
            .frame(width: 30, height: 30, alignment: .leading)
            .contentTransition(reduced ? .opacity : .symbolEffect(.replace))
            .modifier(BusyRotation(active: hero.busy && !reduced))
            .accessibilityHidden(true)
    }
}

/// The busy symbol turns while the tunnel works (iOS 18 and later; still
/// before, and with Reduce Motion).
private struct BusyRotation: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.symbolEffect(.rotate, options: .repeat(.continuous), isActive: active)
        } else {
            content
        }
    }
}

/// The power control: a 64 pt glass circle while the VPN is up or busy, a
/// "Connect" capsule while it is off. One element for VoiceOver and the UI
/// tests: a toggle named "VPN" whose value is the status line.
struct PowerControl: View {
    let hero: HomeHero
    let strings: IOSStrings
    let prominent: Bool
    /// The hero's bottom colour, under the circle's glass.
    let base: Color
    let action: () -> Void
    @Environment(\.reducedMotion) private var reduced
    @Namespace private var glass

    private var isOff: Bool { hero.tone == .off && !hero.busy }

    var body: some View {
        Button(action: action) {
            content
        }
        .buttonStyle(PressScale(reduced: reduced))
        .disabled(!hero.enabled)
        .accessibilityIdentifier("connectControl")
        .accessibilityLabel(strings("home.vpn"))
        .accessibilityValue(hero.status)
        .accessibilityHint(hero.actionTitle)
        .accessibilityAddTraits(.isToggle)
        .sensoryFeedback(trigger: hero.state) { old, new in Haptics.hero(from: old, to: new)?.sensory }
        .animation(Motion.spring(reduced), value: isOff)
    }

    // Glass only through DesignTokens: the capsule is (tinted) glass on the
    // surface; the circle sits on the coloured hero, so it takes the
    // on-colour glass that keeps the white glyph at 3:1 or more.
    @ViewBuilder private var content: some View {
        WTGlassContainer {
            if isOff {
                capsuleLabel
                    .foregroundStyle(prominent ? .white : WTColor.accent)
                    .wtGlass(Capsule(), tint: prominent ? WTColor.accent : nil, interactive: true)
                    .wtGlassID("power", in: glass)
                    .transition(.opacity)
            } else {
                circleLabel
                    .wtGlassOnColour(Circle(), base: base, interactive: true, id: "power", namespace: glass)
                    .transition(.opacity)
            }
        }
    }

    private var capsuleLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: "power").fontWeight(.semibold)
            Text(strings("home.connect"))
        }
            .font(.headline)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, WTSpace.l)
            .frame(height: 44)
            .contentShape(Capsule())
    }

    private var circleLabel: some View {
        ZStack {
            ProgressRing(tint: .white, busy: hero.busy, spins: !reduced)
                .padding(-4)
            Image(systemName: "power")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 64, height: 64)
        .contentShape(Circle())
    }
}

/// The account switcher's and status capsule's state dot: a different shape
/// per state, so it never relies on colour alone.
struct StateDot: View {
    let hero: HomeHero

    var body: some View {
        let (symbol, color): (String, Color) = {
            if hero.busy { return ("circle.lefthalf.filled", WTColor.accent) }
            switch hero.tone {
            case .on: return ("circle.fill", WTTint.direct.text)
            case .warning: return ("circle.fill", WTTint.heroWarn.text)
            case .progress: return ("circle.lefthalf.filled", WTColor.accent)
            case .off: return ("circle", WTColor.textSecondary)
            }
        }()
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }
}

/// The ring around the power control while it works: a faint track and a
/// short arc that circles it (driven by the display's timeline, so it stops
/// exactly when the work does). Without `spins` (Reduce Motion) the arc
/// stands still.
private struct ProgressRing: View {
    let tint: Color
    let busy: Bool
    let spins: Bool

    var body: some View {
        TimelineView(.animation(paused: !busy || !spins)) { context in
            let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1) / 1.1
            ZStack {
                Circle().stroke(tint.opacity(0.25), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: 0.28)
                    .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(spins ? turn * 360 : -90))
            }
        }
        .opacity(busy ? 1 : 0)
        .accessibilityHidden(true)
    }
}

/// A gentle press: the control shrinks a little under the finger (not with
/// Reduce Motion).
private struct PressScale: ButtonStyle {
    let reduced: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduced ? 0.94 : 1)
            .animation(reduced ? nil : .spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// The status capsule appears in the top bar once the hero scrolled under it
/// (iOS 18 and later).
private struct HeroScrollTracking: ViewModifier {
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

/// Tiles fade softly under the glass top bar (iOS 26).
private struct SoftTopEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
        }
    }
}

private extension View {
    /// A Home list row drawn edge to edge in the section's width, on no
    /// background (the hero, the tiles, the card).
    func clearRow(bottom: CGFloat) -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: bottom, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

/// Diagnostics shared from Home › More, as a .txt file.
struct SharedDiagnostics: Identifiable {
    let id = UUID()
    let fileURL: URL

    init(text: String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wantastic-diagnostics.txt")
        try? Data(text.utf8).write(to: url, options: .atomic)
        fileURL = url
    }
}

// MARK: - Switches

/// A switch with a leading icon circle that shows a spinner while its
/// action runs.
struct PendingToggle: View {
    let toggle: HomeToggle
    /// The spinner's spoken label ("Working…").
    let workingLabel: String
    var icon: (String, WTTint)?
    let set: (Bool) -> Void
    var identifier = ""
    @Environment(\.reducedMotion) private var reduced

    init(toggle: HomeToggle, workingLabel: String, icon: (String, WTTint)? = nil, set: @escaping (Bool) -> Void) {
        self.toggle = toggle
        self.workingLabel = workingLabel
        self.icon = icon
        self.set = set
    }

    var body: some View {
        HStack(spacing: WTSpace.m) {
            Toggle(isOn: Binding(get: { toggle.isOn }, set: { set($0) })) {
                HStack(spacing: WTSpace.m) {
                    if let icon { WTIconCircle(icon.0, tint: icon.1) }
                    Text(toggle.title).font(WTType.rowTitle)
                }
            }
            .disabled(!toggle.enabled)
            .accessibilityIdentifier(identifier)
            if toggle.pending {
                ProgressView()
                    .accessibilityLabel(workingLabel)
                    .transition(.opacity)
            }
        }
        .animation(Motion.spring(reduced), value: toggle.pending)
    }

    func switchIdentifier(_ id: String) -> PendingToggle {
        var copy = self
        copy.identifier = id
        return copy
    }
}

// MARK: - Exit node sheet

/// The exit-node sheet (section 4.3): "Don't use an exit node", then the
/// candidates with their path circles.
struct ExitNodeSheet: View {
    @Bindable var model: AppModel
    @Environment(\.reducedMotion) private var reduced
    @Environment(\.dismiss) private var dismiss

    private var s: IOSStrings { model.strings }

    var body: some View {
        let picker = model.exitPicker
        let candidates = model.controller.status?.exitNodeState?.candidates ?? []
        NavigationStack {
            List {
                Section {
                    Button {
                        Task { await model.stopUsingExit() }
                    } label: {
                        row(title: s("exit.none"), detail: nil, icon: ("nosign", .exitOff), checked: picker.noneChecked,
                            pending: false)
                    }
                    .buttonStyle(.plain)
                    .disabled(!picker.noneEnabled)
                    .accessibilityIdentifier("exit-none")
                    .denseRow()
                }
                Section {
                    if let message = picker.message, picker.rows.isEmpty {
                        ContentUnavailableView(message, systemImage: "arrow.up.forward.circle")
                            .listRowBackground(Color.clear)
                    }
                    ForEach(picker.rows) { item in
                        let candidate = candidates.first { $0.ip == item.ip }
                        Button {
                            Task { await model.useExit(ip: item.ip, name: item.name) }
                        } label: {
                            row(title: item.name, detail: item.detail, icon: icon(candidate), checked: item.checked,
                                pending: item.pending)
                        }
                        .buttonStyle(.plain)
                        .disabled(!item.enabled)
                        .opacity(item.enabled || item.checked || item.pending ? 1 : 0.55)
                        .accessibilityIdentifier("exit-" + item.ip)
                        .denseRow()
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: WTSpace.s) {
                        Text(s("home.exitFooter"))
                        if let error = model.errorMessage, model.errorContext == .exit {
                            Text(error).foregroundStyle(WTColor.danger)
                            WTGetHelpButton(s("help.get"))
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
            .navigationTitle(s("exit.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Label(s("common.close"), systemImage: "xmark")
                    }
                    .accessibilityIdentifier("exitSheetClose")
                }
            }
            .animation(Motion.spring(reduced), value: picker)
            .refreshable { await model.ping(ip: nil, count: 1) }
            .task { await model.ping(ip: nil, count: 1) }
            .sensoryFeedback(.selection, trigger: picker.rows.first(where: \.pending)?.ip)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func icon(_ candidate: ExitCandidate?) -> (String, WTTint) {
        guard let candidate, candidate.online else { return ("moon.fill", .exitOff) }
        return candidate.path == "direct" ? ("arrow.left.arrow.right", .direct) : ("server.rack", .relay)
    }

    private func row(title: String, detail: String?, icon: (String, WTTint), checked: Bool, pending: Bool) -> some View {
        HStack(spacing: WTSpace.m) {
            WTIconCircle(icon.0, tint: icon.1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(WTType.rowTitle).foregroundStyle(.primary)
                if let detail, !detail.isEmpty {
                    Text(detail).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                        .monospacedDigit()
                        .contentTransition(.opacity)
                }
            }
            Spacer()
            if pending {
                ProgressView()
                    .transition(.opacity)
            } else if checked {
                Image(systemName: "checkmark").foregroundStyle(WTColor.accent).fontWeight(.semibold)
                    .transition(reduced ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
