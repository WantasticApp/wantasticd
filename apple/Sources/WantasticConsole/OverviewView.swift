// The window is AppKit-hosted SwiftUI (NSPasteboard, NSImage, WKWebView via
// NSViewRepresentable, navigationSubtitle): macOS only. The stores, session
// and strings beside it build for every platform the package declares.
#if os(macOS)
import SwiftUI
import WantasticConsoleAPI

/// Overview: devices online/total (live), traffic, fleet uptime (days with
/// data only), recent activity, plan, and "This Mac".
public struct OverviewView: View {
    let session: ConsoleSession
    let showDevice: (String) -> Void
    @State private var store: OverviewStore
    @Environment(\.consoleStrings) private var s

    public init(session: ConsoleSession, showDevice: @escaping (String) -> Void) {
        self.session = session
        self.showDevice = showDevice
        _store = State(initialValue: OverviewStore(session: session))
    }

    public var body: some View {
        LoadableContent(data: store.summary, retry: { await store.refresh() }) { summary in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    StaleBanner(data: store.summary)
                    thisMac
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                        Card(title: s("overview.devices"), systemImage: "desktopcomputer") {
                            Text(s("overview.devicesValue", ["online": "\(summary.peersOnline)", "total": "\(summary.peersTotal)"]))
                                .font(.title2.weight(.semibold))
                                .contentTransition(.numericText())
                        }
                        Card(title: s("overview.traffic"), systemImage: "arrow.up.arrow.down") {
                            Text(s("overview.trafficValue", ["rx": s.bytes(summary.bytesRx), "tx": s.bytes(summary.bytesTx)]))
                                .font(.title3.weight(.semibold))
                        }
                        Card(title: s("overview.uptime"), systemImage: "waveform.path.ecg") {
                            uptime(summary.uptime)
                        }
                        Card(title: s("overview.plan"), systemImage: "creditcard") {
                            Text(plan(summary.subscription))
                                .font(.title3.weight(.semibold))
                        }
                    }
                    activity(summary.activity)
                }
                .padding(20)
            }
        }
        .navigationTitle(s("nav.overview"))
        .task(id: session.refreshToken) { await store.run() }
    }

    @ViewBuilder private var thisMac: some View {
        switch store.thisMac {
        case .inAccount(let peer):
            GroupBox {
                HStack {
                    Image(systemName: "laptopcomputer").font(.title2).accessibilityHidden(true)
                    VStack(alignment: .leading) {
                        Text(peer.displayName).font(.headline)
                        Text(s.ltr(peer.assignedIp)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    PresenceLabel(online: peer.isOnline, lastSeen: peer.lastSeen)
                    Button(s("overview.thisMacShow")) { showDevice(peer.id) }
                }
            } label: {
                Text(s("overview.thisMac")).accessibilityAddTraits(.isHeader)
            }
        case .otherAccount:
            Label(s("overview.thisMacOther"), systemImage: "laptopcomputer")
                .foregroundStyle(.secondary)
        case .unknown:
            EmptyView()
        }
    }

    @ViewBuilder private func uptime(_ uptime: FleetUptime?) -> some View {
        if let uptime, let percent = uptime.percentSkippingNoData {
            VStack(alignment: .leading, spacing: 6) {
                Text(s.percent(percent)).font(.title2.weight(.semibold))
                Text(s("overview.uptimeValue", ["percent": s.percent(percent), "days": "\(uptime.daysWithData)"]))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                UptimeBars(bars: uptime.bars)
                    .frame(height: 18)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(s("overview.uptime"))
            .accessibilityValue(s("overview.uptimeValue", ["percent": s.percent(percent), "days": "\(uptime.daysWithData)"]))
        } else {
            Text(s("overview.uptimeNone")).foregroundStyle(.secondary)
        }
    }

    private func plan(_ sub: SubscriptionSummary?) -> String {
        guard let sub else { return "—" }
        let status = sub.status.isEmpty ? "" : " · " + s.subscriptionStatus(sub.status)
        return s.tier(sub.tier) + status
    }

    private func activity(_ items: [DashboardActivity]) -> some View {
        GroupBox {
            if items.isEmpty {
                Text(s("overview.activityNone")).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { item in
                        HStack(alignment: .firstTextBaseline) {
                            Image(systemName: symbol(item.type)).foregroundStyle(.secondary).accessibilityHidden(true)
                            VStack(alignment: .leading) {
                                Text(item.title)
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if let at = item.timestamp {
                                Text(s.relative(at)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } label: {
            Text(s("overview.activity")).accessibilityAddTraits(.isHeader)
        }
    }

    private func symbol(_ type: String) -> String {
        switch type {
        case "ssh": return "terminal"
        case "winbox": return "square.grid.2x2"
        case "login": return "person.badge.key"
        default: return "clock"
        }
    }
}

/// One bar per day; days with no data are drawn hollow and not counted.
struct UptimeBars: View {
    let bars: [FleetUptimeBar]

    var body: some View {
        GeometryReader { geo in
            let count = max(bars.count, 1)
            let width = max(1, geo.size.width / CGFloat(count) - 1)
            HStack(alignment: .bottom, spacing: 1) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, bar in
                    if bar.hasData {
                        Rectangle()
                            .fill(color(bar.score))
                            .frame(width: width, height: max(2, geo.size.height * bar.score))
                    } else {
                        Rectangle()
                            .stroke(Color.secondary.opacity(0.4), lineWidth: 0.5)
                            .frame(width: width, height: geo.size.height)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func color(_ score: Double) -> Color {
        score >= 0.99 ? .green : score >= 0.9 ? .yellow : .orange
    }
}

struct Card<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        GroupBox {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(title, systemImage: systemImage)
                .accessibilityAddTraits(.isHeader)
        }
        .accessibilityElement(children: .combine)
    }
}

#endif
