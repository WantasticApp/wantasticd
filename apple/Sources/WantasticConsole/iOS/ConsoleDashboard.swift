// The Console tab's dashboard and the pieces the iPhone app reuses
// (ios/UI_REDESIGN.md section 6).
#if os(iOS)
import SwiftUI
import UIKit
import WantasticConsoleAPI

/// The signed-in root: the account card, four tiles from the dashboard
/// summary, then Manage and In the web console.
struct ConsoleDashboardList: View {
    let session: ConsoleSession
    let overview: OverviewStore
    /// Opens a native section (Overview, Devices, Account, Billing).
    let open: (ConsoleSection) -> Void
    @Environment(\.consoleStrings) private var s
    @Environment(\.designScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let summary = overview.summary.value
        let failed = summary == nil && overview.summary.error != nil && !overview.summary.isLoading
        Section {
            accountCard(summary)
                .dashboardRow(bottom: WTSpace.m)
            ConsoleSummaryTiles(summary: summary, loading: summary == nil && !failed, open: open)
                .dashboardRow(bottom: failed ? WTSpace.l : WTSpace.xs)
            if failed {
                WTAttentionCard(symbol: "exclamationmark.triangle.fill", tint: .danger, title: s("console.loadFailed"),
                                message: overview.summary.error ?? "", buttonTitle: s("common.retry"),
                                buttonIdentifier: "consoleRetry", helpTitle: s("common.getHelp")) {
                    Task { await overview.refresh() }
                }
                .dashboardRow(bottom: WTSpace.xs)
            }
        }
        Section(s("console.manage")) {
            ForEach(nativeIOSSections) { section in
                Button {
                    open(section)
                } label: {
                    WTIconRow(s(section.titleKey), symbol: section.symbol, tint: Self.tint(section)) {
                        if section == .billing, let plan = plan(summary?.subscription) {
                            Text(plan).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary).lineLimit(1)
                        }
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .flipsForRightToLeftLayoutDirection(true)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("console-" + section.rawValue)
                .denseRow()
            }
        }
        Section {
            ForEach(browserIOSSections) { section in
                ConsoleBrowserRow(session: session, section: section).denseRow()
            }
        } header: {
            Text(ConsoleTabText.inBrowser(s))
        }
    }

    static func tint(_ section: ConsoleSection) -> WTTint {
        switch section {
        case .overview: return .exit
        case .devices: return .devices
        case .account: return .relay
        case .billing: return .exitOff
        case .topology: return .relay
        case .exitNodes: return .exit
        case .localAccess: return .direct
        case .access: return .heroWarn
        }
    }

    private func accountCard(_ summary: DashboardSummary?) -> some View {
        HStack(spacing: WTSpace.m) {
            WTInitialsCircle(session.email.isEmpty ? "W" : session.email, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.email.isEmpty ? s("window.title") : s.ltr(session.email))
                    .font(WTType.cardTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let plan = plan(summary?.subscription) {
                    Text(plan).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                }
            }
            Spacer(minLength: 0)
        }
        .wtCard()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("consoleAccountCard")
    }

    private func plan(_ sub: SubscriptionSummary?) -> String? {
        guard let sub else { return nil }
        let status = sub.status.isEmpty ? "" : " · " + s.subscriptionStatus(sub.status)
        return s.tier(sub.tier) + status
    }
}

/// The four dashboard tiles (devices online, fleet uptime, traffic, recent
/// activity) from `GetTenantDashboardSummary`; "—" without data.
struct ConsoleSummaryTiles: View {
    let summary: DashboardSummary?
    let loading: Bool
    /// Tapping a tile opens its section; nil: the tiles only show.
    var open: ((ConsoleSection) -> Void)?
    @Environment(\.consoleStrings) private var s
    @Environment(\.designScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let dash = "—"
        let devices = summary.map { "\($0.peersOnline)" } ?? dash
        let devicesCaption = summary.map { s("console.tile.devicesOf", ["total": "\($0.peersTotal)"]) }
        let percent = summary?.uptime?.percentSkippingNoData
        let uptime = percent.map { s.percent($0) } ?? dash
        let uptimeCaption = summary?.uptime.flatMap { u in
            u.daysWithData > 0 ? s("console.tile.uptimeCaption", ["days": "\(u.daysWithData)"]) : nil
        }
        let traffic = summary.map { s.bytes($0.bytesRx) } ?? dash
        let trafficCaption = summary.map { "↑ " + s.bytes($0.bytesTx) }
        let activity = summary.map { "\($0.activity.count)" } ?? dash
        let last = summary?.activity.compactMap(\.timestamp).max()
        let activityCaption = last.map { s("console.tile.activityLast", ["time": s.relative($0)]) }
        let minHeight = scale.tileMinHeight(caption: true)
        return Grid(horizontalSpacing: WTSpace.m, verticalSpacing: WTSpace.m) {
            GridRow {
                tile("laptopcomputer.and.iphone", devices, s("console.tile.devices"), devicesCaption, .devices,
                     minHeight, id: "consoleTileDevices") { open?(.devices) }
                tile("clock.arrow.circlepath", uptime, s("overview.uptime"), uptimeCaption, .direct, minHeight,
                     id: "consoleTileUptime") { open?(.overview) }
            }
            GridRow {
                tile("arrow.up.arrow.down", traffic, s("overview.traffic"), trafficCaption, .exit, minHeight,
                     id: "consoleTileTraffic") { open?(.overview) }
                tile("list.bullet", activity, s("overview.activity"), activityCaption, .relay, minHeight,
                     id: "consoleTileActivity") { open?(.overview) }
            }
        }
        .redacted(reason: loading ? .placeholder : [])
    }

    @ViewBuilder private func tile(_ symbol: String, _ value: String, _ label: String, _ caption: String?, _ tint: WTTint,
                      _ minHeight: CGFloat, id: String, action: @escaping () -> Void) -> some View {
        let content = WTSummaryTile(symbol: symbol, value: value, label: label, caption: caption, tint: tint,
                                    minHeight: minHeight, reduced: reduceMotion)
        let a11y = [label, value, caption].compactMap { $0 }.joined(separator: ", ")
        if open != nil {
            Button(action: action) { content }
                .buttonStyle(WTTileButtonStyle(reduced: reduceMotion))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(a11y)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier(id)
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(a11y)
                .accessibilityIdentifier(id)
        }
    }

}

/// A section that opens in Safari, with `client=app-ios` on its URL.
struct ConsoleBrowserRow: View {
    let session: ConsoleSession
    let section: ConsoleSection
    @Environment(\.consoleStrings) private var s

    var body: some View {
        Button {
            if let page = section.webPage { session.open(page) }
        } label: {
            WTIconRow(s(section.titleKey), symbol: section.symbol, tint: ConsoleDashboardList.tint(section)) {
                Image(systemName: "arrow.up.forward.app")
                    .foregroundStyle(WTColor.textSecondary)
                    .accessibilityLabel(s("nav.opensInBrowser"))
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("console-" + section.rawValue)
    }
}

/// The account's devices matching `query`, for the iPhone app's search
/// (ios/UI_REDESIGN.md section 4.4).
public struct ConsoleDeviceSearchSection: View {
    let session: ConsoleSession
    let query: String
    let title: String
    @Binding var found: Int
    /// True until the first device list arrived or failed (the search shows
    /// no "No Results" before then).
    @Binding var loading: Bool
    let select: (String) -> Void
    @State private var store: DevicesStore

    public init(session: ConsoleSession, query: String, title: String, found: Binding<Int>, loading: Binding<Bool>,
                select: @escaping (String) -> Void) {
        self.session = session
        self.query = query
        self.title = title
        _found = found
        _loading = loading
        self.select = select
        _store = State(initialValue: DevicesStore(session: session))
    }

    public var body: some View {
        let rows = store.visible
        let pending = store.peers.value == nil && store.peers.error == nil
        Section(title) {
            if pending && rows.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(session.strings("common.loading"))
            }
            ForEach(rows, id: \.id) { peer in
                Button {
                    select(peer.id)
                } label: {
                    DeviceRow(peer: peer, thisDevice: store.isThisMac(peer))
                }
                .buttonStyle(.plain)
            }
        }
        .environment(\.consoleStrings, session.strings)
        .task { if store.peers.value == nil { await store.refresh() } }
        .onChange(of: query, initial: true) { _, q in store.search = q }
        .onChange(of: rows.count, initial: true) { _, count in found = count }
        .onChange(of: pending, initial: true) { _, now in loading = now }
    }
}

extension View {
    /// A dashboard row drawn edge to edge on no background.
    func dashboardRow(bottom: CGFloat) -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: bottom, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}
#endif
