// The device page on iPhone and iPad (MAC_MAIN_WINDOW.md section 9, in the
// iOS design kit of ios/UI_REDESIGN.md): an inset grouped list with the
// header card, a row of remote-access buttons, then Device, Network and
// Tools sections whose rows push each tab. One `GetDeviceState` when the page
// opens; pull to refresh (or the toolbar button) asks the device once.
#if os(iOS)
import SafariServices
import SwiftUI
import UIKit
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit
import WantasticTerminal

struct DevicePageScreen: View {
    let session: ConsoleSession
    let host: any ConsoleDeviceHost
    let peerID: String
    @State private var detail: DeviceDetailStore
    @State private var page: DevicePageModel?
    @State private var actions = DeviceActions()
    @Environment(\.consoleStrings) private var s
    @Environment(\.dismiss) private var dismiss

    init(session: ConsoleSession, host: any ConsoleDeviceHost, peerID: String) {
        self.session = session
        self.host = host
        self.peerID = peerID
        _detail = State(initialValue: DeviceDetailStore(peerID: peerID, session: session))
    }

    private var ctx: DeviceContext { DeviceContext(session: session, host: host, d: session.deviceStrings(host)) }

    var body: some View {
        let ctx = self.ctx
        LoadableContent(data: detail.peer, retry: { await detail.refresh() }) { peer in
            content(peer, ctx)
        }
        .task(id: peerID) { await detail.run() }
        .task(id: detail.peer.value?.publicKey ?? "") { await openPage(ctx) }
        .onChange(of: host.tunnelIsUp, initial: true) { _, up in host.deviceTools.tunnelChanged(up: up) }
        .deviceActions(actions, ctx: ctx, screen: DeviceActions.pageScreen)
        .alert(detail.actionError ?? "", isPresented: Binding(get: { detail.actionError != nil },
                                                              set: { if !$0 { detail.actionError = nil } })) {
            Button(s("common.getHelp")) { UIApplication.shared.open(WTHelp.docsURL) }
            Button(s("common.close"), role: .cancel) {}
        }
    }

    /// The page opened (or the device became known): one `GetDeviceState`,
    /// then the one-shot check when the device doesn't report its remote
    /// access (section 8.4).
    private func openPage(_ ctx: DeviceContext) async {
        guard let peer = detail.peer.value, !peer.publicKey.isEmpty else { return }
        if page?.publicKey != peer.publicKey {
            let model = DevicePageModel(publicKey: peer.publicKey, api: host.deviceAPI(for: session))
            // The management tabs (settings, data model, backups, RouterOS,
            // fiber, links, mesh) are shared with the Mac (DEVICE_PARITY.md).
            model.managementTabs = true
            page = model
        }
        guard let page else { return }
        await page.load()
        if page.error == nil { host.deviceTools.noteReport(page.data?.remote, publicKey: peer.publicKey) }
        await host.deviceTools.runCheck(publicKey: peer.publicKey, address: ctx.address(peer), access: ctx.access(peer))
    }

    private func refresh() async {
        async let console: Void = detail.refresh()
        if let page, let peer = detail.peer.value {
            await page.refresh()
            if page.error == nil { host.deviceTools.noteReport(page.data?.remote, publicKey: peer.publicKey) }
        }
        _ = await console
    }

    private func content(_ peer: Peer, _ ctx: DeviceContext) -> some View {
        let d = ctx.d
        let tabs = page?.tabs(peer: peer) ?? [.overview, .information, .tools]
        let network = tabs.filter { ![.overview, .information, .tools].contains($0) }
        return List {
            Section {
                DeviceHeaderCard(ctx: ctx, peer: peer, page: page)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: WTSpace.m, trailing: 0))
                    .listRowBackground(Color.clear)
                RemoteButtonsRow(ctx: ctx, peer: peer, actions: actions)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: WTSpace.xs, trailing: 0))
                    .listRowBackground(Color.clear)
            }
            .listRowSeparator(.hidden)

            if let page, page.isStale(peer: peer) {
                Section {
                    DeviceNotice(symbol: "clock.badge.exclamationmark", tint: .heroWarn,
                                 text: d("header.stale", ["age": d.relative(page.state?.lastSyncAt)]))
                    Button(d("header.refresh")) { Task { await refresh() } }
                        .disabled(page.syncing)
                    WTGetHelpButton(d("common.getHelp"))
                }
            } else if let page, page.data != nil, page.state == nil {
                Section {
                    DeviceNotice(symbol: "tray", tint: .exitOff, text: d("header.neverReported"))
                }
            }
            if let page, let error = page.error, page.data == nil {
                Section {
                    DeviceNotice(symbol: "exclamationmark.triangle", tint: .heroWarn,
                                 text: d("state.loadFailed") + " " + ctx.errorText(error))
                    Button(d("state.tryAgain")) { Task { await page.load() } }
                    WTGetHelpButton(d("common.getHelp"))
                }
            }

            Section(d("section.device")) {
                tabLink(.overview, ctx, peer)
                tabLink(.information, ctx, peer)
            }
            if !network.isEmpty {
                Section(d("section.network")) {
                    ForEach(network) { tab in tabLink(tab, ctx, peer) }
                }
            } else if page == nil || (page?.loading ?? false) && page?.data == nil {
                Section(d("section.network")) {
                    HStack(spacing: WTSpace.s) {
                        ProgressView()
                        Text(d("state.loading")).foregroundStyle(WTColor.textSecondary)
                    }
                }
            }
            Section(d("tab.tools")) {
                ToolRows(ctx: ctx, peer: peer, page: page, actions: actions, screen: DeviceActions.pageScreen,
                         includesRemoteAccess: true)
            }
        }
        .listStyle(.insetGrouped)
        .denseList()
        .contentMargins(.top, WTSpace.s, for: .scrollContent)
        .navigationTitle(peer.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await refresh() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if page?.syncing == true {
                    ProgressView().accessibilityLabel(d("header.refreshing"))
                } else {
                    Button {
                        Task { await refresh() }
                    } label: {
                        Label(d("header.refresh"), systemImage: "arrow.clockwise")
                    }
                    .disabled(page == nil)
                    .accessibilityIdentifier("devicePageRefresh")
                }
            }
        }
    }

    private func tabLink(_ tab: DeviceTab, _ ctx: DeviceContext, _ peer: Peer) -> some View {
        NavigationLink {
            DeviceTabScreen(tab: tab, ctx: ctx, peerID: peerID, detail: detail, page: page, actions: actions,
                            onRemoved: { dismiss() })
        } label: {
            WTIconRow(ctx.d.tabTitle(tab), symbol: tab.symbol, tint: Self.tint(tab)) {
                if let count = count(tab) {
                    Text("\(count)").foregroundStyle(WTColor.textSecondary).monospacedDigit()
                }
            }
        }
        .accessibilityIdentifier("device-tab-\(tab.rawValue)")
    }

    private func count(_ tab: DeviceTab) -> Int? {
        guard let data = page?.data else { return nil }
        switch tab {
        case .interfaces: return data.interfaces.count
        case .wifi: return data.wifi.stations.count
        case .lan: return data.lan.count
        case .users: return data.users.accounts.filter { !$0.hidden }.count
        case .routes: return data.routes.count
        case .dns: return data.dns.leases.isEmpty ? nil : data.dns.leases.count
        default: return nil
        }
    }

    static func tint(_ tab: DeviceTab) -> WTTint {
        switch tab {
        case .overview: return .exit
        case .interfaces, .routes: return .relay
        case .wifi, .cellular: return .exit
        case .lan, .dns: return .direct
        case .users: return .devices
        case .firewall: return .heroWarn
        case .information: return .exitOff
        case .tools: return .devices
        case .settings, .dataModel, .backups: return .devices
        case .routeros, .fiber, .links: return .relay
        case .easyMesh, .wantasticMesh: return .exit
        }
    }
}

// MARK: - Header

struct DeviceHeaderCard: View {
    let ctx: DeviceContext
    let peer: Peer
    let page: DevicePageModel?

    var body: some View {
        let d = ctx.d
        let sys = page?.data?.system
        let system = peer.fingerprint?.summary.isEmpty == false ? peer.fingerprint!.summary : peer.deviceFamily
        let maker = sys?.manufacturer.flatMap { system.localizedCaseInsensitiveContains($0) ? nil : $0 }
        let product = [system, [maker, sys?.model].compactMap { $0 }.joined(separator: " ")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        VStack(spacing: WTSpace.s) {
            WTIconCircle(ctx.symbol(peer), tint: peer.isOnline ? .direct : .exitOff, size: 56, gradient: true)
            Text(peer.displayName)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            WTStatusCapsule(peer.isOnline ? d("header.online") : ctx.session.strings.presence(online: false, lastSeen: peer.lastSeen),
                            symbol: peer.isOnline ? "circle.fill" : "circle", tint: peer.isOnline ? .direct : .exitOff)
            if !product.isEmpty {
                Text(product).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                    .multilineTextAlignment(.center)
            }
            if !peer.assignedIp.isEmpty || !peer.endpoint.isEmpty {
                HStack(spacing: WTSpace.s) {
                    if !peer.assignedIp.isEmpty {
                        Text(d.ltr(peer.assignedIp)).font(.footnote.monospaced())
                    }
                    if !peer.endpoint.isEmpty {
                        Text("·").foregroundStyle(WTColor.textSecondary)
                        Text(d.ltr(Self.host(of: peer.endpoint)) + (peer.endpointCountryCode.isEmpty ? "" : " (\(peer.endpointCountryCode))"))
                            .font(.footnote.monospaced())
                    }
                }
                .foregroundStyle(WTColor.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            if peer.isShared && !peer.viewerCanWrite {
                Text(d("header.shared", ["owner": peer.ownerName]))
                    .font(.caption).foregroundStyle(WTColor.textSecondary)
            }
            if page?.syncing == true {
                HStack(spacing: WTSpace.xs) {
                    ProgressView().controlSize(.small)
                    Text(d("header.refreshing"))
                }
                .font(.caption).foregroundStyle(WTColor.textSecondary)
            } else if let at = page?.state?.lastSyncAt {
                Text(d("header.lastReported", ["age": d.relative(at)]))
                    .font(.caption).foregroundStyle(WTColor.textSecondary)
            }
        }
        .frame(maxWidth: .infinity)
        .wtCard()
        .contextMenu {
            if !peer.assignedIp.isEmpty {
                Button(d("common.copyAddress"), systemImage: "doc.on.doc") { UIPasteboard.general.string = peer.assignedIp }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("deviceHeader")
    }

    /// "198.51.100.7:51820" → "198.51.100.7".
    static func host(of endpoint: String) -> String {
        if endpoint.hasPrefix("["), let end = endpoint.firstIndex(of: "]") {
            return String(endpoint[endpoint.index(after: endpoint.startIndex)..<end])
        }
        let parts = endpoint.split(separator: ":")
        return parts.count == 2 ? String(parts[0]) : endpoint
    }
}

/// The header's glass buttons: only actions that apply; SSH is the one
/// prominent action. Without direct reach they stay tappable and explain why.
struct RemoteButtonsRow: View {
    let ctx: DeviceContext
    let peer: Peer
    let actions: DeviceActions

    var body: some View {
        let d = ctx.d
        let endpoints = ctx.endpoints(peer)
        let access = ctx.access(peer)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: WTSpace.s) {
                ForEach(endpoints) { e in
                    button(d.remoteTitle(e.kind), e.kind.symbol, id: e.kind.rawValue, prominent: e.kind == .ssh,
                           dimmed: access != .ok) {
                        actions.remote(e, peer: peer, ctx: ctx, from: DeviceActions.pageScreen)
                    }
                }
                if ctx.webChoice(peer) != nil {
                    button(d("action.web"), "globe", id: "web", prominent: false, dimmed: false) {
                        actions.web(peer: peer, ctx: ctx, from: DeviceActions.pageScreen)
                    }
                }
                NavigationLink {
                    PingScreen(ctx: ctx, peer: peer)
                } label: {
                    Label(d("action.ping"), systemImage: "wave.3.right")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, WTSpace.xs)
                        .frame(minHeight: 30)
                }
                .wtSecondaryButton()
                .accessibilityIdentifier("device-action-ping")
            }
            .padding(.horizontal, WTSpace.xs)
            .padding(.vertical, 2)
        }
        .environment(\.layoutDirection, ctx.d.isRightToLeft ? .rightToLeft : .leftToRight)
    }

    @ViewBuilder
    private func button(_ title: String, _ symbol: String, id: String, prominent: Bool, dimmed: Bool,
                        action: @escaping () -> Void) -> some View {
        let label = Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, WTSpace.xs)
            .frame(minHeight: 30)
        if prominent {
            Button(action: action) { label }
                .wtProminentButton(tint: WTColor.accent)
                .opacity(dimmed ? 0.55 : 1)
                .accessibilityIdentifier("device-action-\(id)")
        } else {
            Button(action: action) { label }
                .wtSecondaryButton()
                .opacity(dimmed ? 0.55 : 1)
                .accessibilityIdentifier("device-action-\(id)")
        }
    }
}

/// An inline notice row: a symbol and text, never colour alone.
struct DeviceNotice: View {
    let symbol: String
    let tint: WTTint
    let text: String

    var body: some View {
        Label {
            Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint.text)
        }
    }
}

// MARK: - Tool rows (the page's Tools section and the Tools tab)

struct ToolRows: View {
    let ctx: DeviceContext
    let peer: Peer
    let page: DevicePageModel?
    let actions: DeviceActions
    let screen: String
    var includesRemoteAccess = false

    var body: some View {
        let d = ctx.d
        let endpoints = ctx.endpoints(peer)
        let choice = ctx.webChoice(peer)
        let webURL = choice.flatMap { LaunchTargets.webURL(address: ctx.address(peer), port: $0.port, https: $0.https) }
        if includesRemoteAccess {
            NavigationLink {
                DeviceToolsTabScreen(ctx: ctx, peer: peer, page: page, actions: actions)
            } label: {
                row(d("tools.remoteAccess"), remoteSummary(endpoints), "dot.radiowaves.left.and.right", .direct)
            }
            .accessibilityIdentifier("device-tool-remote")
        }
        NavigationLink {
            PingScreen(ctx: ctx, peer: peer)
        } label: {
            row(d("tools.ping"), d("tools.pingDetail"), "wave.3.right", .exit)
        }
        .accessibilityIdentifier("device-tool-ping")
        NavigationLink {
            TraceScreen(ctx: ctx, peer: peer)
        } label: {
            row(d("tools.trace"), d("tools.traceDetail"), "point.topleft.down.to.point.bottomright.curvepath", .relay)
        }
        .accessibilityIdentifier("device-tool-trace")
        actionRow(d("tools.ssh"), d("tools.sshDetail"), "terminal", .direct, id: "ssh") {
            let port = endpoints.first { $0.kind == .ssh }?.port ?? 22
            actions.ssh(peer: peer, port: port, ctx: ctx, from: screen)
        }
        actionRow(d("tools.web"), webURL.map { d("tools.webDetail", ["url": $0.absoluteString]) } ?? d("tools.webConsoleDetail"),
                  "globe", .devices, id: "web") {
            actions.web(peer: peer, ctx: ctx, from: screen)
        }
        if DeviceTabCatalog.isRouterOS(peer) {
            actionRow(d("tools.winbox"), d("tools.winboxDetail", ["address": d.ltr(peer.assignedIp)]),
                      "square.grid.3x3", .exitOff, id: "winbox") {
                actions.winbox(peer: peer, ctx: ctx)
            }
        }
        ForEach(endpoints.filter { $0.kind != .ssh }) { e in
            actionRow(d.remoteTitle(e.kind), d(e.kind == .vnc ? "tools.vncDetail" : "tools.rdpDetail"), e.kind.symbol,
                      .relay, id: e.kind.rawValue) {
                actions.remote(e, peer: peer, ctx: ctx, from: screen)
            }
        }
        actionRow(d("tools.webConsole"), d("tools.webConsoleDetail"), "safari", .exitOff, id: "webconsole", external: true) {
            ctx.session.open(.device(id: peer.id, section: "tools"))
        }
    }

    private func remoteSummary(_ endpoints: [RemoteEndpoint]) -> String {
        let d = ctx.d
        if endpoints.isEmpty {
            if ctx.host.deviceTools.checking.contains(peer.publicKey) { return d("tools.checking") }
            return d.reason(ctx.access(peer)) ?? d("tools.noAnswer")
        }
        return endpoints.map { d.remoteTitle($0.kind) }.joined(separator: " · ")
    }

    private func row(_ title: String, _ detail: String, _ symbol: String, _ tint: WTTint) -> some View {
        HStack(spacing: WTSpace.m) {
            WTIconCircle(symbol, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(WTType.rowTitle)
                Text(detail).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary).lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func actionRow(_ title: String, _ detail: String, _ symbol: String, _ tint: WTTint, id: String,
                           external: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                row(title, detail, symbol, tint).foregroundStyle(.primary)
                Spacer(minLength: WTSpace.s)
                Image(systemName: external ? "arrow.up.forward.app" : "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(WTColor.textSecondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("device-tool-\(id)")
    }
}

// MARK: - Actions: SSH, Screen Share, Remote Desktop, web page, Winbox

/// What a device page asks the system or the user for. Each screen of the
/// page presents only the requests it made, so a pushed screen never
/// presents from under another one.
@MainActor
@Observable
final class DeviceActions {
    static let pageScreen = "page"

    enum Notice: Identifiable {
        case access(DirectAccess)
        case vncMissing(address: String)
        case rdpMissing(address: String)
        case failed(String)

        var id: String {
            switch self {
            case .access: return "access"
            case .vncMissing: return "vnc"
            case .rdpMissing: return "rdp"
            case .failed(let s): return "failed:" + s
            }
        }
    }

    struct SSHRequest: Identifiable {
        let id = UUID()
        var target: SSHTarget
        var path: String?
    }

    struct WebRequest: Identifiable {
        let id = UUID()
        let url: URL
    }

    var screen = pageScreen
    var notice: Notice?
    var sshRequest: SSHRequest?
    var terminal: TerminalSessionModel?
    var web: WebRequest?

    func remote(_ e: RemoteEndpoint, peer: Peer, ctx: DeviceContext, from screen: String) {
        switch e.kind {
        case .ssh: ssh(peer: peer, port: e.port, ctx: ctx, from: screen)
        case .vnc: vnc(peer: peer, port: e.port, ctx: ctx, from: screen)
        case .rdp: rdp(peer: peer, port: e.port, ctx: ctx, from: screen)
        }
    }

    private func reachable(_ peer: Peer, _ ctx: DeviceContext, _ screen: String) -> Bool {
        self.screen = screen
        let access = ctx.access(peer)
        if access != .ok {
            notice = .access(access)
            return false
        }
        return true
    }

    func ssh(peer: Peer, port: Int, ctx: DeviceContext, from screen: String) {
        guard reachable(peer, ctx, screen) else { return }
        let user = SSHUserMemory().user(for: peer.id) ?? ""
        let target = SSHTarget(deviceID: peer.id, deviceName: peer.displayName, address: ctx.address(peer), port: port,
                               user: user)
        sshRequest = SSHRequest(target: target, path: ctx.host.tunnelPeer(publicKey: peer.publicKey)?.path)
    }

    /// The connect form's Connect: the terminal opens at once and shows
    /// "Connecting…" while the session starts.
    func startTerminal(_ request: SSHRequest, credentials: SSHCredentials, ctx: DeviceContext) {
        SSHUserMemory().remember(request.target.user, for: request.target.deviceID)
        let model = TerminalSessionModel(target: request.target, knownHosts: ctx.host.knownHosts,
                                         secrets: ctx.host.sshSecrets, strings: ctx.d)
        let host = ctx.host
        model.makeSession = { host.makeSSHSession($0) }
        if let path = request.path, !path.isEmpty { model.pathWord = path }
        sshRequest = nil
        terminal = model
        model.connect(credentials)
    }

    func vnc(peer: Peer, port: Int, ctx: DeviceContext, from screen: String) {
        guard reachable(peer, ctx, screen) else { return }
        let address = ctx.address(peer)
        let url = LaunchTargets.vncURL(address: address, port: port)
        guard DeviceLauncher.canOpen(url) else {
            notice = .vncMissing(address: address)
            return
        }
        DeviceLauncher.open(url) { [weak self] in self?.notice = .vncMissing(address: address) }
    }

    func rdp(peer: Peer, port: Int, ctx: DeviceContext, from screen: String) {
        guard reachable(peer, ctx, screen) else { return }
        let address = ctx.address(peer)
        let url = LaunchTargets.rdpURI(address: address, port: port)
        guard DeviceLauncher.canOpen(url) else {
            notice = .rdpMissing(address: port == 3389 ? address : "\(address):\(port)")
            return
        }
        DeviceLauncher.open(url) { [weak self] in self?.notice = .rdpMissing(address: address) }
    }

    /// Section 6.4: the device's page over the tunnel when this iPhone
    /// reaches it; otherwise the web console's device tools, whose
    /// in-console browser goes through the hub.
    func web(peer: Peer, ctx: DeviceContext, from screen: String) {
        self.screen = screen
        if ctx.access(peer) == .ok, let choice = ctx.webChoice(peer),
           let url = LaunchTargets.webURL(address: ctx.address(peer), port: choice.port, https: choice.https) {
            web = WebRequest(url: url)
        } else {
            ctx.session.open(.device(id: peer.id, section: "tools"))
        }
    }

    /// No WinBox exists for iOS: the web console's Winbox page.
    func winbox(peer: Peer, ctx: DeviceContext) {
        ctx.session.open(.device(id: peer.id, section: "winbox"))
    }
}

extension View {
    func deviceActions(_ actions: DeviceActions, ctx: DeviceContext, screen: String) -> some View {
        modifier(DeviceActionsPresenter(actions: actions, ctx: ctx, screen: screen))
    }
}

private struct DeviceActionsPresenter: ViewModifier {
    @Bindable var actions: DeviceActions
    let ctx: DeviceContext
    let screen: String

    private func mine<T>(_ value: T?) -> T? { actions.screen == screen ? value : nil }

    func body(content: Content) -> some View {
        let d = ctx.d
        content
            .sheet(item: Binding(get: { mine(actions.sshRequest) }, set: { actions.sshRequest = $0 })) { request in
                SSHConnectSheet(ctx: ctx, request: request) { request, credentials in
                    actions.startTerminal(request, credentials: credentials, ctx: ctx)
                }
            }
            .fullScreenCover(item: Binding(get: { mine(actions.terminal) }, set: { actions.terminal = $0 })) { model in
                TerminalScreen(ctx: ctx, model: model) { actions.terminal = nil }
            }
            .sheet(item: Binding(get: { mine(actions.web) }, set: { actions.web = $0 })) { request in
                SafariView(url: request.url).ignoresSafeArea()
            }
            .alert(title(actions.notice), isPresented: Binding(get: { mine(actions.notice) != nil },
                                                               set: { if !$0 { actions.notice = nil } }),
                   presenting: actions.notice) { notice in
                switch notice {
                case .access(let access):
                    if access == .tunnelDown {
                        Button(d("tools.connect")) { Task { await ctx.host.connectTunnel() } }
                    }
                case .vncMissing(let address):
                    Button(d("common.copyAddress")) { UIPasteboard.general.string = address }
                case .rdpMissing(let address):
                    Button(d("rdp.get")) { UIApplication.shared.open(LaunchTargets.windowsAppIOSStoreURL) }
                    Button(d("common.copyAddress")) { UIPasteboard.general.string = address }
                case .failed:
                    EmptyView()
                }
                Button(d("common.getHelp")) { UIApplication.shared.open(WTHelp.docsURL) }
                Button(d("common.close"), role: .cancel) {}
            } message: { notice in
                Text(message(notice))
            }
    }

    private func title(_ notice: DeviceActions.Notice?) -> String {
        let d = ctx.d
        switch notice {
        case .access(let access): return d.reason(access) ?? ""
        case .vncMissing: return d("vnc.noApp")
        case .rdpMissing: return d("rdp.missing")
        case .failed(let text): return text
        case nil: return ""
        }
    }

    private func message(_ notice: DeviceActions.Notice) -> String {
        let d = ctx.d
        switch notice {
        case .access: return ""
        case .vncMissing(let address): return d("vnc.noAppBody") + "\n" + d.ltr(address)
        case .rdpMissing(let address): return d("rdp.getBody") + "\n" + d.ltr(address)
        case .failed: return ""
        }
    }
}

/// The device's own web page, in Safari's view inside the app.
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        return SFSafariViewController(url: url, configuration: config)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif
