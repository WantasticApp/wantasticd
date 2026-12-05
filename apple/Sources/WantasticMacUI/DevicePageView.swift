#if os(macOS)
import os
import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

/// The device page (MAC_MAIN_WINDOW.md section 5.1): header card with the
/// remote-access actions, a tab strip with only the tabs that have data, and
/// the tab. One `GetDeviceState` when it opens; Refresh does one sync.
public struct DevicePageView: View {
    let model: MainWindowModel
    let device: Peer
    @State private var page: DevicePageModel?
    @State private var detail: DeviceDetailStore?
    @State private var tool: ToolSheet?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: MainWindowModel, device: Peer) {
        self.model = model
        self.device = device
    }

    static let log = Logger(subsystem: "app.wantastic.mac", category: "device-page")

    public var body: some View {
        let d = model.deviceStrings
        let current = detail?.peer.value ?? device
        // The width is read, never demanded: the page's sections stack
        // when the column is narrow instead of widening it.
        GeometryReader { geo in
        ScrollView {
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                if let page {
                    DeviceHeader(model: model, device: current, page: page, tool: $tool)
                    let failed = page.error != nil && page.data == nil
                    // One message per cause: no stale banner over an error,
                    // and never "Last reported —".
                    if page.isStale(peer: current) && !failed {
                        if let at = page.state?.lastSyncAt {
                            banner(d("header.stale", ["age": d.relative(at)]), page: page)
                        } else {
                            banner(d("header.neverReported"), page: page)
                        }
                    }
                    if !failed {
                        TabStrip(model: model, page: page, tabs: page.tabs(peer: current))
                    }
                    if let error = page.error, page.data == nil {
                        if DeviceTabCatalog.isRouterOS(current) {
                            // No WUSP details from this MikroTik: its RouterOS
                            // overview (identity, uptime, CPU, interfaces)
                            // over the RouterOS API instead of an error.
                            Label(d("header.neverReportedRouterOS"), systemImage: "info.circle")
                                .font(.subheadline).foregroundStyle(WTColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            RouterOSTab(d: d, device: current, page: page)
                        } else {
                            ErrorCard(title: d("state.loadFailed"), message: errorText(error), retryTitle: d("state.tryAgain"),
                                      helpTitle: d("common.getHelp")) { Task { await page.load() } }
                        }
                    } else if page.data == nil && page.loading {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 160)
                    } else {
                        DeviceTabContent(model: model, device: current, page: page, detail: detail, tool: $tool)
                            .id(page.selectedTab)
                            .transition(.opacity)
                    }
                }
            }
            // An exact width from the column: content never widens it.
            .frame(width: max(0, min(geo.size.width - 2 * MacScale.margin, 1000)), alignment: .leading)
            .padding(.vertical, MacScale.sectionGap)
            .frame(width: geo.size.width)
            .animation(restrained(reduceMotion, .easeInOut(duration: 0.15)), value: page?.selectedTab)
        }
        .environment(\.narrowPage, geo.size.width < 760)
        }
        .background(MacScale.pageBackground)
        .navigationTitle(current.displayName)
        .navigationSubtitle(d.ltr(current.assignedIp))
        .task(id: device.id) {
            guard let api = model.deviceAPI else { return }
            let page = DevicePageModel(publicKey: device.publicKey, api: api)
            page.managementTabs = true
            if let tab = model.pendingDeviceTab {
                page.selectedTab = tab
                model.pendingDeviceTab = nil
            }
            self.page = page
            let detail = DeviceDetailStore(peerID: device.id, session: model.consoleSession())
            self.detail = detail
            async let run: Void = detail.run()
            await page.load()
            if let error = page.error {
                // The real reason, for Console.app and diagnostics.
                Self.log.error("device \(device.id, privacy: .public) details: \(error, privacy: .public)")
            }
            model.noteReport(page.data?.remote, publicKey: device.publicKey)
            // One short ping when the page opens (never repeated on its own).
            let ping = model.devicePing(device.id)
            if !ping.hasRun && device.isOnline {
                let access = model.directAccess(publicKey: device.publicKey, name: device.displayName,
                                                address: device.assignedIp, online: device.isOnline)
                ping.start(model: model, address: device.assignedIp, deviceID: device.id, fromMac: access == .ok, count: 5)
            }
            await runCheck(page)
            _ = await run
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await refresh() }
                } label: {
                    Label(d("header.refresh"), systemImage: "arrow.clockwise")
                }
                .disabled(page?.syncing ?? true)
                .help(d("header.refresh"))
                Menu {
                    ToolsMenuItems(model: model, device: current, tool: $tool)
                } label: {
                    Label(d("action.tools"), systemImage: "wrench.and.screwdriver")
                }
                .help(d("action.tools"))
                Button {
                    model.hooks.openDeviceWindow(device.id)
                } label: {
                    Label(d("action.newWindow"), systemImage: "macwindow.badge.plus")
                }
                .help(d("action.newWindow"))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticRefresh)) { _ in
            Task { await refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticDeviceTool)) { note in
            guard let raw = note.object as? String, note.userInfo?["device"] as? String == device.id else { return }
            handleTool(raw, current: current)
        }
        .sheet(item: $tool) { sheet in
            switch sheet {
            case .ping: PingSheet(model: model, device: current)
            case .trace: TraceSheet(model: model, device: current)
            }
        }
    }

    private func refresh() async {
        guard let page else { return }
        await page.refresh()
        model.noteReport(page.data?.remote, publicKey: device.publicKey)
        await detail?.refresh()
    }

    private func runCheck(_ page: DevicePageModel) async {
        let access = model.directAccess(publicKey: device.publicKey, name: device.displayName,
                                        address: device.assignedIp, online: device.isOnline)
        await model.runCheck(publicKey: device.publicKey, address: device.assignedIp, access: access)
    }

    /// Device menu commands (section 11).
    private func handleTool(_ raw: String, current: Peer) {
        switch raw {
        case "ping": tool = .ping
        case "trace": tool = .trace
        case "web": DeviceActions.openWeb(model: model, device: current)
        case "winbox": model.launcher.winbox(address: current.assignedIp, user: "")
        default:
            if let kind = RemoteKind(rawValue: raw) {
                let port = model.endpoints(publicKey: current.publicKey).first { $0.kind == kind }?.port ?? kind.defaultPort
                let access = model.directAccess(publicKey: current.publicKey, name: current.displayName,
                                                address: current.assignedIp, online: current.isOnline)
                if access == .ok {
                    model.openRemote(kind, name: current.displayName, publicKey: current.publicKey,
                                     address: current.assignedIp, port: port)
                } else {
                    model.launcher.explain(access)
                }
            } else if raw.hasPrefix("tab:"), let n = Int(raw.dropFirst(4)), let page {
                let tabs = page.tabs(peer: current)
                if n == -1, let i = tabs.firstIndex(of: page.selectedTab) {
                    page.selectedTab = tabs[(i + 1) % tabs.count]
                } else if n == -2, let i = tabs.firstIndex(of: page.selectedTab) {
                    page.selectedTab = tabs[(i - 1 + tabs.count) % tabs.count]
                } else if n >= 1, n <= tabs.count {
                    page.selectedTab = tabs[n - 1]
                }
            }
        }
    }

    private func banner(_ text: String, page: DevicePageModel) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.badge.exclamationmark").foregroundStyle(WTTint.heroWarn.text)
            Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(model.deviceStrings("header.refresh")) { Task { await page.refresh() } }
                .disabled(page.syncing)
            WTGetHelpButton(model.deviceStrings("common.getHelp"), iconOnly: true)
        }
        .padding(10)
        .background(WTTint.heroWarn.text.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }

    private func errorText(_ raw: String) -> String {
        switch raw {
        case "timeout": return model.deviceStrings("state.timeout")
        case "offline": return model.deviceStrings("state.offline")
        default:
            // Foundation's catch-all says nothing; name the likely cause.
            if raw.isEmpty || raw.localizedCaseInsensitiveContains("unexpected error") || raw.contains("NSURLErrorDomain")
                || raw.contains("error 0") {
                return model.deviceStrings("header.neverReported")
            }
            return raw
        }
    }
}

extension Notification.Name {
    /// Device menu: `object` is "ssh", "vnc", "rdp", "web", "winbox", "ping",
    /// "trace", or "tab:<n>" (-1 next, -2 previous); `userInfo["device"]`
    /// is the console device id it is for.
    public static let wantasticDeviceTool = Notification.Name("app.wantastic.deviceTool")
}

enum ToolSheet: String, Identifiable {
    case ping, trace
    var id: String { rawValue }
}

// MARK: - Header

struct DeviceHeader: View {
    let model: MainWindowModel
    let device: Peer
    let page: DevicePageModel
    @Binding var tool: ToolSheet?

    var body: some View {
        let d = model.deviceStrings
        let sys = page.data?.system
        let system = device.fingerprint?.summary.isEmpty == false ? device.fingerprint!.summary : device.deviceFamily
        let maker = sys?.manufacturer.flatMap { system.localizedCaseInsensitiveContains($0) ? nil : $0 }
        let product = [maker, sys?.model].compactMap { $0 }.joined(separator: " ")
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                WTIconCircle(symbol, tint: device.isOnline ? .direct : .exitOff, size: MacScale.headerIcon)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        StatusWord(text: device.isOnline ? d("header.online") : d("header.offline"), online: device.isOnline)
                        if !system.isEmpty || !product.isEmpty {
                            Text("· " + [system, product].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(WTColor.textSecondary)
                        }
                    }
                    Text(device.displayName).font(.title2.bold())
                    // Addresses side by side when they fit, else stacked:
                    // never truncated.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { addresses(separator: true) }
                        VStack(alignment: .leading, spacing: 2) { addresses(separator: false) }
                    }
                    if device.isShared && !device.viewerCanWrite {
                        Text(d("header.shared", ["owner": device.ownerName]))
                            .font(.caption).foregroundStyle(WTColor.textSecondary)
                    }
                    if page.syncing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(d("header.refreshing")).font(.caption).foregroundStyle(WTColor.textSecondary)
                        }
                    } else if let at = page.state?.lastSyncAt {
                        Text(d("header.lastReported", ["age": d.relative(at)]))
                            .font(.caption).foregroundStyle(WTColor.textSecondary)
                    }
                }
                Spacer(minLength: 0)
            }
            actions
        }
        .padding(.bottom, 2)
    }

    @ViewBuilder private func addresses(separator: Bool) -> some View {
        AddressChip(text: device.assignedIp)
        if !device.endpoint.isEmpty {
            if separator { Text("·").foregroundStyle(WTColor.textSecondary) }
            AddressChip(text: device.endpoint.split(separator: ":").dropLast().joined(separator: ":")
                .nilIfEmpty ?? device.endpoint,
                        suffix: device.endpointCountryCode.isEmpty ? nil : "(\(device.endpointCountryCode))")
        }
    }

    private var symbol: String {
        let f = (device.fingerprint?.osFamily ?? device.deviceFamily).lowercased()
        if f.contains("mac") || f.contains("darwin") { return "laptopcomputer" }
        if f.contains("windows") { return "pc" }
        if f.contains("ios") || f.contains("android") { return "iphone" }
        if f.contains("routeros") || f.contains("openwrt") || f.contains("router") { return "wifi.router" }
        if f.contains("linux") { return "server.rack" }
        return "desktopcomputer"
    }

    /// One action bar: remote kinds (detected or not), web page, Winbox, ping.
    private var actions: some View {
        let web = WebPortPicker.choose(ports: device.discoveredPorts, family: device.fingerprint?.osFamily ?? device.deviceFamily)
        let ping = model.devicePing(device.id)
        return HStack(spacing: 8) {
            ActionBar(model: model, name: device.displayName, publicKey: device.publicKey, address: device.assignedIp,
                      online: device.isOnline,
                      web: web == nil ? nil : { DeviceActions.openWeb(model: model, device: device) },
                      winbox: DeviceTabCatalog.isRouterOS(device) ? { model.launcher.winbox(address: device.assignedIp, user: "") } : nil,
                      ping: { tool = .ping }, pinging: ping.running)
            Spacer(minLength: 0)
        }
    }
}

/// An address with a copy button (always left to right).
struct AddressChip: View {
    let text: String
    var suffix: String?

    var body: some View {
        HStack(spacing: 4) {
            ltrText(text).font(.subheadline.monospaced()).textSelection(.enabled)
            if let suffix { Text(suffix).font(.caption).foregroundStyle(WTColor.textSecondary) }
            Button { copyToPasteboard(text) } label: { Image(systemName: "doc.on.doc").font(.caption) }
                .buttonStyle(.borderless)
                .help(text)
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

enum DeviceActions {
    /// Section 6.4: the direct page over the tunnel when reachable; else the
    /// web console's device tools page.
    @MainActor
    static func openWeb(model: MainWindowModel, device: Peer) {
        let access = model.directAccess(publicKey: device.publicKey, name: device.displayName,
                                        address: device.assignedIp, online: device.isOnline)
        let choice = WebPortPicker.choose(ports: device.discoveredPorts,
                                          family: device.fingerprint?.osFamily ?? device.deviceFamily)
        if access == .ok, let choice,
           let url = LaunchTargets.webURL(address: device.assignedIp, port: choice.port, https: choice.https) {
            model.launcher.web(url)
        } else {
            model.consoleSession().open(.device(id: device.id, section: "tools"))
        }
    }
}

// MARK: - Tab strip

struct TabStrip: View {
    let model: MainWindowModel
    @Bindable var page: DevicePageModel
    let tabs: [DeviceTab]
    /// Each chip's natural width, measured off-screen once per title.
    @State private var widths: [DeviceTab: CGFloat] = [:]
    @State private var moreWidth: CGFloat = 96
    @State private var available: CGFloat = 0

    private let spacing: CGFloat = 6

    /// As many chips as fit the strip's width, in order; the rest go in the
    /// More menu, which always stays at the trailing edge. No horizontal
    /// scrolling, so no tab is ever hidden without an affordance.
    static func visibleCount(widths: [CGFloat], available: CGFloat, moreWidth: CGFloat, spacing: CGFloat) -> Int {
        guard available > 0 else { return widths.count }
        let total = widths.reduce(0, +) + spacing * CGFloat(max(widths.count - 1, 0))
        if total <= available { return widths.count }
        var used = moreWidth
        var n = 0
        for w in widths {
            let next = used + spacing + w
            if next > available { break }
            used = next
            n += 1
        }
        return max(n, 1)
    }

    var body: some View {
        // The menu may name the selected tab: room for the widest title.
        let reserve = max(moreWidth, (widths.values.max() ?? 0) + 22)
        let count = Self.visibleCount(widths: tabs.map { widths[$0] ?? 110 }, available: available,
                                      moreWidth: reserve, spacing: spacing)
        let shown = Array(tabs.prefix(count))
        let more = Array(tabs.dropFirst(count))
        HStack(spacing: spacing) {
            ForEach(shown) { tab in
                chip(tab)
            }
            Spacer(minLength: 0)
            if !more.isEmpty {
                moreMenu(more)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
        // The measuring row: every chip at its natural size, invisible.
        .background(alignment: .topLeading) {
            HStack(spacing: spacing) {
                ForEach(tabs) { tab in
                    chip(tab)
                        .fixedSize()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths[tab] = $0 }
                }
                moreMenu([])
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { moreWidth = max($0, 60) }
            }
            .fixedSize()
            .hidden()
            .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
        .onChange(of: tabs) { _, new in
            if !new.contains(page.selectedTab) { page.selectedTab = .overview }
        }
        .accessibilityElement(children: .contain)
    }

    private func chip(_ tab: DeviceTab) -> some View {
        ChipButton(title: model.deviceStrings.tabTitle(tab), symbol: tab.symbol, selected: page.selectedTab == tab) {
            withAnimation(.easeOut(duration: 0.15)) { page.selectedTab = tab }
        }
        .accessibilityIdentifier("device-tab-\(tab.rawValue)")
    }

    private func moreMenu(_ more: [DeviceTab]) -> some View {
        let d = model.deviceStrings
        let inMore = more.contains(page.selectedTab)
        return Menu {
            ForEach(more) { tab in
                Button { page.selectedTab = tab } label: { Label(d.tabTitle(tab), systemImage: tab.symbol) }
            }
        } label: {
            Label(inMore ? d.tabTitle(page.selectedTab) : d("tab.more"), systemImage: inMore ? page.selectedTab.symbol : "ellipsis.circle")
                .font(.subheadline.weight(inMore ? .semibold : .regular))
        }
        .menuIndicator(.visible)
        .tint(inMore ? .accentColor : nil)
        .fixedSize()
        .accessibilityIdentifier("device-tab-more")
    }
}

// MARK: - Tools menu

struct ToolsMenuItems: View {
    let model: MainWindowModel
    let device: Peer
    @Binding var tool: ToolSheet?

    var body: some View {
        let d = model.deviceStrings
        ForEach(model.endpoints(publicKey: device.publicKey)) { e in
            Button(d.remoteTitle(e.kind)) {
                let access = model.directAccess(publicKey: device.publicKey, name: device.displayName,
                                                address: device.assignedIp, online: device.isOnline)
                if access == .ok {
                    model.openRemote(e.kind, name: device.displayName, publicKey: device.publicKey,
                                     address: device.assignedIp, port: e.port, nla: e.requiresNLA)
                } else {
                    model.launcher.explain(access)
                }
            }
        }
        Button(d("action.ping")) { tool = .ping }
        Button(d("action.trace")) { tool = .trace }
        Button(d("action.web")) { DeviceActions.openWeb(model: model, device: device) }
        if DeviceTabCatalog.isRouterOS(device) {
            Button(d("action.winbox")) { model.launcher.winbox(address: device.assignedIp, user: "") }
        }
    }
}
#endif


private struct NarrowPageKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The device page's column is narrow: side-by-side sections stack.
    var narrowPage: Bool {
        get { self[NarrowPageKey.self] }
        set { self[NarrowPageKey.self] = newValue }
    }
}
