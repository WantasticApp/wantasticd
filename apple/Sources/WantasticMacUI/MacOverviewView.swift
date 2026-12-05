#if os(macOS)
import SwiftUI
import WantasticConsole
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

/// Console › Overview for the Mac: one even row of figures, the fleet
/// uptime strip (the page's one strong element), traffic by device and
/// This Mac on the left; recent activity, folded into sentences, on the
/// right when the window is wide.
struct MacOverviewView: View {
    let model: MainWindowModel
    let session: ConsoleSession
    @State private var store: OverviewStore

    init(model: MainWindowModel, session: ConsoleSession) {
        self.model = model
        self.session = session
        _store = State(initialValue: OverviewStore(session: session))
    }

    var body: some View {
        LoadableContent(data: store.summary, retry: { await store.refresh() }) { summary in
            ScrollView {
                VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                    StaleBanner(data: store.summary)
                    figures(summary)
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: MacScale.sectionGap) {
                            mainColumn(summary).frame(minWidth: 520)
                            OverviewActivity(model: model, items: summary.activity).frame(width: 340)
                        }
                        VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                            mainColumn(summary)
                            OverviewActivity(model: model, items: summary.activity)
                        }
                    }
                }
                .macPane(maxWidth: 1180)
            }
        }
        .task(id: session.refreshToken) { await store.run() }
    }

    // MARK: Figures

    private func figures(_ summary: DashboardSummary) -> some View {
        let c = model.consoleStrings
        let m = model.mac
        let uptime = summary.uptime?.percentSkippingNoData
        return Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                FigureCard(label: m("overview.devicesOnline"),
                           value: m("overview.ofTotal", ["n": "\(summary.peersOnline)", "total": "\(summary.peersTotal)"]),
                           caption: summary.peersTotal > summary.peersOnline
                               ? m("overview.offlineCount", ["n": "\(summary.peersTotal - summary.peersOnline)"]) : nil) {
                    model.selection = .devices
                }
                FigureCard(label: m("overview.uptime"), value: uptime.map { c.percent($0) } ?? "—",
                           caption: summary.uptime.map { m("overview.daysWithData", ["n": "\($0.daysWithData)"]) })
                FigureCard(label: m("overview.trafficSince"), value: c.bytes(summary.bytesRx + summary.bytesTx),
                           caption: "↓ \(c.bytes(summary.bytesRx))  ↑ \(c.bytes(summary.bytesTx))")
                FigureCard(label: m("overview.plan"), value: summary.subscription.map { c.tier($0.tier) } ?? "—",
                           caption: summary.subscription.flatMap { $0.status.isEmpty ? nil : c.subscriptionStatus($0.status) }) {
                    model.selection = .account
                }
            }
        }
    }

    // MARK: Left column

    @ViewBuilder private func mainColumn(_ summary: DashboardSummary) -> some View {
        let m = model.mac
        VStack(alignment: .leading, spacing: MacScale.sectionGap) {
            if let uptime = summary.uptime, !uptime.bars.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(m("overview.uptimeTitle")).font(.headline)
                    Text(m("overview.uptimeNote", ["days": "\(uptime.daysWithData)", "window": "\(max(uptime.windowDays, uptime.bars.count))"]))
                        .font(.subheadline).foregroundStyle(WTColor.textSecondary)
                    UptimeStrip(bars: uptime.bars, model: model)
                }
                .padding(18)
                .background(WTColor.surface, in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(WTColor.hairline))
            }
            trafficCard
            thisMacCard
        }
    }

    @ViewBuilder private var trafficCard: some View {
        let c = model.consoleStrings
        let items = (model.devices?.peers.value ?? [])
            .map { TopTrafficBars.Item(id: $0.id, name: $0.displayName, bytes: $0.rxBytes + $0.txBytes) }
            .filter { $0.bytes > 0 }
            .sorted { $0.bytes > $1.bytes }
            .prefix(5)
        if !items.isEmpty {
            MacSection(model.mac("overview.trafficTitle"), footer: model.mac("overview.trafficNote")) {
                TopTrafficBars(items: Array(items), format: { c.bytes($0) })
                    .padding(14)
            }
        }
    }

    @ViewBuilder private var thisMacCard: some View {
        switch store.thisMac {
        case .inAccount(let peer):
            MacSection(model.mac("home.thisMac")) {
                HStack(alignment: .center, spacing: 12) {
                    WTIconCircle("laptopcomputer", tint: peer.isOnline ? .direct : .exitOff, size: MacScale.cardIcon)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(peer.displayName).font(.headline)
                        HStack(spacing: 8) {
                            StatusWord(text: peer.isOnline ? model.deviceStrings("header.online") : model.deviceStrings("header.offline"),
                                       online: peer.isOnline)
                            ltrText(peer.assignedIp).font(.subheadline.monospaced()).foregroundStyle(WTColor.textSecondary)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 8)
                }
                .padding(14)
                Divider().padding(.horizontal, 14)
                HStack(spacing: 8) {
                    Button(model.mac("overview.showThisMac")) { model.openDevice(peer.id) }
                        .buttonStyle(.borderedProminent)
                    Button(model.mac("toolbar.copyVPN")) { model.copy(peer.assignedIp) }
                        .buttonStyle(.bordered)
                    Spacer()
                }
                .controlSize(.small)
                .padding(14)
            }
        case .otherAccount:
            MacSection(model.mac("home.thisMac")) {
                Label(model.consoleStrings("overview.thisMacOther"), systemImage: "laptopcomputer")
                    .foregroundStyle(WTColor.textSecondary)
                    .padding(14)
            }
        case .unknown:
            EmptyView()
        }
    }
}

/// One figure: label above, value, a quiet caption; equal height in its row.
struct FigureCard: View {
    let label: String
    let value: String
    var caption: String?
    var action: (() -> Void)?

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(WTColor.textSecondary).lineLimit(1)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                .contentTransition(.numericText())
            Text(caption ?? " ").font(.caption).foregroundStyle(WTColor.textSecondary).lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WTColor.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WTColor.hairline))
        .accessibilityElement(children: .combine)
        if let action {
            Button(action: action) { content.contentShape(Rectangle()) }
                .buttonStyle(.plain)
        } else {
            content
        }
    }
}

// MARK: - Activity

/// Recent activity as sentences, repeats folded ("×7"), at most eight rows
/// until Show all.
struct OverviewActivity: View {
    let model: MainWindowModel
    let items: [DashboardActivity]
    @State private var showAll = false

    var body: some View {
        let m = model.mac
        let groups = ActivityGroup.group(items)
        let shown = showAll ? groups : Array(groups.prefix(8))
        MacSection(m("overview.activity"), accessory: {
            if groups.count > 8 {
                Button(showAll ? m("overview.showLess") : m("overview.showAll", ["n": "\(groups.count)"])) {
                    showAll.toggle()
                }
                .buttonStyle(.link)
                .font(.subheadline)
            }
        }) {
            if groups.isEmpty {
                Text(model.consoleStrings("overview.activityNone")).foregroundStyle(WTColor.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            } else {
                ForEach(Array(shown.enumerated()), id: \.element.id) { i, g in
                    if i > 0 { RowDivider(inset: 44) }
                    ActivityRow(model: model, group: g)
                }
            }
        }
    }
}

struct ActivityRow: View {
    let model: MainWindowModel
    let group: ActivityGroup

    var body: some View {
        let text = ActivitySentence.make(group, model.mac)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ActivitySentence.symbol(group.type))
                .font(.system(size: 13))
                .foregroundStyle(WTColor.textSecondary)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(text.sentence).fixedSize(horizontal: false, vertical: true)
                    if group.count > 1 {
                        Text("×\(group.count)").font(.caption.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(WTColor.textSecondary)
                    }
                }
                HStack(spacing: 6) {
                    if group.active {
                        Label(model.mac("overview.activeNow"), systemImage: "circle.fill")
                            .labelStyle(.titleAndIcon)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(WTTint.direct.text)
                            .imageScale(.small)
                    }
                    let when = group.latest.map { model.consoleStrings.relative($0) }
                    let detail = [when.map { group.count > 1 ? model.mac("overview.lastAt", ["when": $0]) : $0 }, text.detail]
                        .compactMap { $0 }.joined(separator: " · ")
                    if !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(WTColor.textSecondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }
}

/// "admin opened Winbox on lux-hex": the hub's activity rows as sentences.
enum ActivitySentence {
    static func symbol(_ type: String) -> String {
        switch type {
        case "ssh": return "terminal"
        case "winbox": return "square.grid.3x3"
        case "login": return "person.badge.key"
        default: return "clock"
        }
    }

    static func make(_ g: ActivityGroup, _ m: MacStrings) -> (sentence: String, detail: String?) {
        let device = g.peerName.isEmpty ? deviceFromTitle(g.title) : g.peerName
        switch g.type {
        case "ssh":
            // Title "user@device" or "SSH · device"; subtitle the client IP.
            let user = g.title.contains("@") ? String(g.title.split(separator: "@").first ?? "") : nil
            let sentence = user.map { m("activity.sshBy", ["user": $0, "device": device]) }
                ?? m("activity.ssh", ["device": device])
            return (sentence, isAddress(g.subtitle) ? g.subtitle : nil)
        case "winbox":
            // Subtitle: the Winbox user, else the client IP.
            let user = isAddress(g.subtitle) || g.subtitle == device || g.subtitle.isEmpty ? nil : g.subtitle
            let sentence = user.map { m("activity.winboxBy", ["user": $0, "device": device]) }
                ?? m("activity.winbox", ["device": device])
            return (sentence, isAddress(g.subtitle) ? g.subtitle : nil)
        case "login":
            let client = ActivityGroup(id: "", type: "", title: "", subtitle: g.title, peerName: "", count: 1, latest: nil,
                                       active: false).meaningfulSubtitle
            let sentence = client.map { m("activity.login", ["client": $0]) } ?? m("activity.loginUnknown")
            return (sentence, g.meaningfulSubtitle)
        default:
            return (g.title, g.meaningfulSubtitle)
        }
    }

    private static func deviceFromTitle(_ title: String) -> String {
        if let r = title.range(of: " · ", options: .backwards) { return String(title[r.upperBound...]) }
        if let at = title.split(separator: "@").last { return String(at) }
        return title
    }

    static func isAddress(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isHexDigit || $0 == "." || $0 == ":" }
    }
}
#endif
