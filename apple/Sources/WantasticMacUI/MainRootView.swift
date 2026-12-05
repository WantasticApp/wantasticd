#if os(macOS)
import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticControl
import WantasticDevicePages
import WantasticKit
import WantasticTray

/// The main window's content (MAC_MAIN_WINDOW.md section 3): sidebar,
/// toolbar and the selected screen.
public struct MainRootView: View {
    @Bindable var model: MainWindowModel
    @State private var columns: NavigationSplitViewVisibility = .all
    /// The sidebar was hidden because the window got too narrow for it (not
    /// by the user): it comes back when the window is wide enough again.
    @State private var autoHidden = false
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: MainWindowModel) {
        self.model = model
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            // A fixed minimum the labels fit in: the sidebar is either fully
            // shown or hidden, never half-collapsed.
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: MacScale.sidebarMin, ideal: 240, max: 300)
        } detail: {
            // The real minimum of every pane (Devices: list + page).
            detail
                .frame(minWidth: MacScale.detailMin, maxWidth: .infinity, maxHeight: .infinity)
        }
        .modifier(DirectionIfNeeded(direction: direction, inherited: inherited))
        // Fully shown or fully hidden: below the width that fits both the
        // sidebar and the detail, the sidebar hides instead of clipping.
        // The window's width from AppKit: the split view itself reports its
        // own minimum when the window is narrower.
        .onChange(of: model.mainWindowWidth, initial: true) { _, width in fitSidebar(width) }
        // Shown again by the user in a window too narrow for it: widen the
        // window rather than squeeze the sidebar.
        .onChange(of: columns) { _, new in
            if new != .detailOnly, model.mainWindowWidth > 0, model.mainWindowWidth < MacScale.sidebarFits {
                autoHidden = false
                model.hooks.ensureMainWidth(MacScale.sidebarFits)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle(title)
        // In the sidebar, so the toolbar keeps its proportions.
        .searchable(text: $model.search, placement: .sidebar, prompt: Text(model.mac("toolbar.search")))
        .modifier(SearchFocus(focused: $searchFocused))
        .toolbar { toolbar }
        .sheet(isPresented: $model.showExitSheet) { ExitSheet(model: model) }
        .modifier(LauncherAlertModifier(model: model))
        .environment(\.consoleStrings, model.consoleStrings)
        .environment(\.locale, Locale(identifier: model.strings.language))
        .task { await model.startConsole() }
        .task(id: model.controller.tunnelStatus) {
            model.tunnelStateChanged()
            await model.refreshAccounts()
        }
        .task(id: model.consoleSignedIn) { await model.refreshConsoleAccount() }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticFocusSearch)) { _ in searchFocused = true }
    }

    /// Arabic reads right to left. AppKit mirrors the window (split view
    /// and toolbar) through the launch's AppleLanguages (AppDelegate.main),
    /// so the whole split view takes the same direction.
    private var direction: LayoutDirection {
        model.isRightToLeft ? .rightToLeft : .leftToRight
    }

    /// AppKit already mirrors the window (system or launch language): the
    /// hosting view inherits that, and setting it again on top of the split
    /// view confused the toolbar's sections.
    private var inherited: LayoutDirection {
        NSApp.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
    }

    private func fitSidebar(_ width: CGFloat) {
        guard width > 0 else { return }
        if width < MacScale.sidebarFits {
            if columns != .detailOnly {
                autoHidden = true
                columns = .detailOnly
            }
        } else if autoHidden {
            autoHidden = false
            columns = .all
        }
    }

    private var title: String {
        guard model.search.isEmpty else { return model.mac("toolbar.search") }
        return model.mac((model.selection ?? .home).titleKey)
    }

    @ViewBuilder private var detail: some View {
        if !model.search.trimmingCharacters(in: .whitespaces).isEmpty {
            SearchResultsView(model: model)
        } else {
            Group {
                switch model.selection ?? .home {
                case .home: MacHomeView(model: model)
                case .peers: PeersPane(model: model)
                case .devices: DevicesPane(model: model)
                case .overview, .account, .topology, .access: ConsolePane(model: model, item: model.selection ?? .overview)
                case .exitNodes: ExitNodesPage(model: model)
                case .localAccess: LocalAccessPage(model: model)
                }
            }
            .id(model.selection)
            .transition(.opacity)
            .animation(restrained(reduceMotion, .easeInOut(duration: 0.15)), value: model.selection)
        }
    }

    // MARK: Toolbar (section 3.4)

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) { AccountSwitcher(model: model) }
        VPNToolbarItem(model: model)
        ToolbarItem(placement: .primaryAction) { MoreMenu(model: model) }
    }
}

/// Sets the layout direction only when AppKit's differs from the app's.
struct DirectionIfNeeded: ViewModifier {
    let direction: LayoutDirection
    let inherited: LayoutDirection

    func body(content: Content) -> some View {
        if direction == inherited {
            content
        } else {
            content.environment(\.layoutDirection, direction)
        }
    }
}

/// ⌘F focuses the toolbar search (macOS 15 and later; on 14 the search
/// field is clicked).
struct SearchFocus: ViewModifier {
    var focused: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.searchFocused(focused)
        } else {
            content
        }
    }
}

extension Notification.Name {
    /// ⌘F from the Edit menu: focus the toolbar search.
    public static let wantasticFocusSearch = Notification.Name("app.wantastic.focusSearch")
    /// ⌘R from the View menu: refresh the current screen.
    public static let wantasticRefresh = Notification.Name("app.wantastic.refresh")
    /// ⌥⌘I: toggle the Peers inspector.
    public static let wantasticToggleInspector = Notification.Name("app.wantastic.toggleInspector")
}

// MARK: - Sidebar

struct SidebarView: View {
    @Bindable var model: MainWindowModel

    var body: some View {
        let m = model.mac
        VStack(spacing: 0) {
            List(selection: $model.selection) {
                Section {
                    item(.home)
                    item(.peers, badge: model.controller.tunnelStatus.isUp ? "\(model.peers.count)" : nil)
                    item(.devices, badge: model.homeDevices.map { "\($0.online)/\($0.total)" })
                }
                Section(m("sidebar.network")) {
                    item(.topology)
                    item(.exitNodes)
                    item(.localAccess)
                    item(.access)
                }
                Section(m("sidebar.console")) {
                    item(.overview)
                    item(.account)
                }
            }
            .listStyle(.sidebar)
            SidebarFooter(model: model)
        }
    }

    private func item(_ item: SidebarItem, badge: String? = nil) -> some View {
        Label {
            Text(model.mac(item.titleKey)).lineLimit(1)
        } icon: {
            WTIconCircle(item.symbol, tint: item.tint, size: MacScale.sidebarIcon)
        }
        .badge(badge.map { Text($0) })
        .tag(item)
        .accessibilityIdentifier("sidebar-\(item.rawValue)")
        .accessibilityLabel(badge.map { "\(model.mac(item.titleKey)), \($0)" } ?? model.mac(item.titleKey))
    }
}

/// The sidebar's footer: the state (shape + word) and the current error
/// with Get help, then Settings (section 3.3, Tailscale pattern).
struct SidebarFooter: View {
    let model: MainWindowModel

    var body: some View {
        let hero = model.home.hero
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(spacing: 8) {
                StateDot(state: hero.state, busy: hero.busy)
                Text(statusWord(hero)).font(.subheadline.weight(.medium))
                Spacer()
            }
            if let error = model.errorMessage {
                VStack(alignment: .leading, spacing: 4) {
                    Text(error).font(.caption).foregroundStyle(WTColor.danger).lineLimit(3)
                    WTGetHelpButton(model.strings("help.get"))
                        .font(.caption)
                }
            }
            Button {
                model.hooks.openSettings(.general)
            } label: {
                Label(model.mac("sidebar.settings"), systemImage: "gearshape")
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("sidebar-settings")
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private func statusWord(_ hero: HomeHero) -> String {
        if hero.busy { return model.mac("status.connecting") }
        switch hero.state {
        case .connected, .exitActive: return model.mac("status.connected")
        case .noInternet: return model.mac("status.noInternet")
        default: return model.mac("status.notConnected")
        }
    }
}

/// The state dot: filled (connected), half (busy / no internet), ring (off).
struct StateDot: View {
    let state: TrayState
    let busy: Bool

    var body: some View {
        let (symbol, color): (String, Color) = {
            if busy { return ("circle.lefthalf.filled", WTTint.heroBusy.text) }
            switch state {
            case .connected, .exitActive: return ("circle.fill", WTTint.direct.text)
            case .noInternet: return ("circle.lefthalf.filled", WTTint.heroWarn.text)
            default: return ("circle", WTColor.textSecondary)
            }
        }()
        Image(systemName: symbol)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }
}

// MARK: - Toolbar items

struct AccountSwitcher: View {
    let model: MainWindowModel

    var body: some View {
        let up = model.controller.tunnelStatus.isUp
        let name = model.activeAccountName ?? model.mac("toolbar.account")
        let hero = model.home.hero
        Menu {
            if up && !model.controller.accounts.isEmpty {
                ForEach(model.controller.accounts) { account in
                    Button {
                        if !account.active { Task { await model.useAccount(account.id) } }
                    } label: {
                        if account.active {
                            Label(model.accountTitle(account), systemImage: "checkmark")
                        } else {
                            Text(model.accountTitle(account))
                        }
                    }
                }
                Divider()
                Button(model.mac("toolbar.addAccount")) { Task { await model.addAccount() } }
            } else {
                Button(name) {}.disabled(true)
                Text(model.mac("toolbar.connectToSwitch"))
            }
            Divider()
            Button(model.mac("toolbar.manageAccounts")) { model.hooks.openSettings(.accounts) }
        } label: {
            HStack(spacing: 6) {
                StateDot(state: hero.state, busy: hero.busy)
                Text(name).lineLimit(1).frame(maxWidth: 180)
            }
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help(hero.status)
        .accessibilityIdentifier("accountMenu")
    }
}

/// The VPN switch as its own toolbar item, without the shared glass
/// backing (on macOS 26 and later a lone small control got an undersized
/// glass circle around it).
struct VPNToolbarItem: ToolbarContent {
    let model: MainWindowModel

    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .primaryAction) { VPNToggle(model: model) }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) { VPNToggle(model: model) }
        }
    }
}

/// The VPN switch: the same op as the hero and the tray's Connect.
struct VPNToggle: View {
    let model: MainWindowModel

    var body: some View {
        let hero = model.home.hero
        HStack(spacing: 6) {
            if hero.busy { ProgressView().controlSize(.small) }
            Toggle(isOn: Binding(get: { hero.isOn }, set: { _ in Task { await model.toggleTunnel() } })) {
                Text(model.mac("toolbar.vpn")).font(.subheadline)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(hero.busy || !hero.enabled || !model.isSignedIn)
            .help(hero.status)
            .accessibilityIdentifier("connectControl")
        }
    }
}

struct MoreMenu: View {
    let model: MainWindowModel

    var body: some View {
        let m = model.mac
        Menu {
            Button(m("toolbar.copyVPN")) { model.copy(model.home.vpnIP) }
                .disabled(!model.controller.tunnelStatus.isUp)
            Button(m("toolbar.copyDiagnostics")) {
                Task {
                    let info = Bundle.main.infoDictionary
                    let text = await model.diagnostics(appVersion: info?["CFBundleShortVersionString"] as? String ?? "",
                                                       build: info?["CFBundleVersion"] as? String ?? "")
                    model.copy(text)
                }
            }
            Button(m("toolbar.openWebConsole")) { model.consoleSession().open(.dashboard) }
            Divider()
            Button(m("toolbar.yourData")) { model.hooks.showDeclaration() }
        } label: {
            Label(m("toolbar.more"), systemImage: "ellipsis.circle")
        }
        .help(m("toolbar.more"))
    }
}

// MARK: - Search (section 3.4)

struct SearchResultsView: View {
    let model: MainWindowModel

    var body: some View {
        let q = model.search.trimmingCharacters(in: .whitespaces)
        let peers = HomeSearch.peers(model.peers, query: q)
        let devices = (model.devices?.peers.value ?? []).filter { d in
            [d.displayName, d.assignedIp, d.publicKey].contains { $0.localizedCaseInsensitiveContains(q) }
        }
        List {
            if !peers.isEmpty {
                Section(model.mac("search.peers")) {
                    ForEach(peers, id: \.publicKey) { p in
                        Button { model.openPeer(p.publicKey) } label: {
                            PeerLine(model: model, peer: p)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !devices.isEmpty {
                Section(model.mac("search.devices")) {
                    ForEach(devices) { d in
                        Button { model.openDevice(d.id) } label: {
                            DeviceLine(model: model, device: d)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .overlay {
            if peers.isEmpty && devices.isEmpty {
                ContentUnavailableView.search(text: q)
            }
        }
    }
}
#endif
