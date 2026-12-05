#if os(macOS)
import AppKit
import Charts
import SwiftUI
import WantasticConsole
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// Charts for the main window, built to the dataviz method: one value axis,
// thin marks (2 pt lines, 8 pt points), a fixed categorical order, status
// colours only with an icon and a word, a legend only for two or more
// series, hover values on every plot, and light/dark steps chosen per
// mode. The categorical steps are the reference palette's first slots,
// validated with validate_palette.js against the window surfaces
// (#ffffff light, #1e1e1e dark): all checks pass in both modes; light aqua
// is below 3:1 and is only ever used with a visible label.

extension Color {
    /// A light/dark pair chosen per mode (not an automatic flip).
    static func viz(_ light: UInt32, _ dark: UInt32) -> Color {
        func ns(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ns(dark) : ns(light)
        })
    }
}

/// The chart colours, by job.
enum Viz {
    /// Categorical slot 1 (blue): a single series, "received".
    static let series1 = Color.viz(0x2A78D6, 0x3987E5)
    /// Categorical slot 2 (orange): "sent".
    static let series2 = Color.viz(0xEB6834, 0xD95926)
    /// Status (fixed, never a series): good / warning / serious / critical.
    static let good = Color(nsColor: NSColor(srgbRed: 0x0C / 255, green: 0xA3 / 255, blue: 0x0C / 255, alpha: 1))
    static let warning = Color(nsColor: NSColor(srgbRed: 0xFA / 255, green: 0xB2 / 255, blue: 0x19 / 255, alpha: 1))
    static let serious = Color(nsColor: NSColor(srgbRed: 0xEC / 255, green: 0x83 / 255, blue: 0x5A / 255, alpha: 1))
    static let critical = Color(nsColor: NSColor(srgbRed: 0xD0 / 255, green: 0x3B / 255, blue: 0x3B / 255, alpha: 1))
    /// Recessive grid and quiet bands.
    static let grid = Color.primary.opacity(0.08)
}

/// Motion that respects Reduce Motion: nil (no animation) when it is on.
@MainActor
func restrained(_ reduceMotion: Bool, _ animation: Animation = .easeOut(duration: 0.2)) -> Animation? {
    reduceMotion ? nil : animation
}

// MARK: - Latency

/// One echo: its sequence number and round trip (nil: no reply).
struct PingSample: Identifiable, Equatable, Sendable {
    let id: Int
    let rtt: Double?
}

/// Latency over one ping run, streaming as replies arrive: a 2 pt line with
/// an 8 pt point per reply, lost echoes as a cross on the baseline, the
/// min–max range as a quiet band with the average as a dashed rule, and a
/// crosshair with the value on hover.
struct LatencyChart: View {
    let samples: [PingSample]
    let strings: DeviceStrings
    var height: CGFloat = 150
    /// Room for this many echoes on the x axis, so the line grows into it.
    var expected: Int = 0
    @State private var hovered: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let stats = PingStats.from(samples.map(\.rtt))
        // About 30 % headroom so the line and the average label never sit
        // on the top edge.
        let top = max(10, (stats.maxMs ?? 10) * 1.3)
        let lastX = max(expected, samples.last?.id ?? 1, 2)
        Chart {
            if let lo = stats.minMs, let hi = stats.maxMs, stats.received > 1 {
                RectangleMark(xStart: .value("start", 1), xEnd: .value("end", lastX),
                              yStart: .value("min", lo), yEnd: .value("max", hi))
                    .foregroundStyle(Viz.series1.opacity(0.14))
            }
            if let avg = stats.avgMs {
                RuleMark(y: .value(strings("ping.avg"), avg))
                    .foregroundStyle(Color.secondary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    // At the trailing edge, inside the plot: clear of the
                    // axis labels and the first points.
                    .annotation(position: .top, alignment: .trailing, spacing: 2) {
                        Text("\(strings("ping.avg")) \(strings.ms(avg))")
                            .font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 3)
                            .background(.background.opacity(0.85), in: RoundedRectangle(cornerRadius: 3))
                    }
            }
            ForEach(samples) { s in
                if let rtt = s.rtt {
                    LineMark(x: .value(strings("ping.seq"), s.id), y: .value(strings("ping.rtt"), rtt))
                        .foregroundStyle(Viz.series1)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                    PointMark(x: .value(strings("ping.seq"), s.id), y: .value(strings("ping.rtt"), rtt))
                        .foregroundStyle(Viz.series1)
                        .symbolSize(64)
                } else {
                    PointMark(x: .value(strings("ping.seq"), s.id), y: .value(strings("ping.rtt"), 0))
                        .foregroundStyle(Viz.critical)
                        .symbol {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Viz.critical)
                        }
                }
            }
            if let hovered, let s = samples.first(where: { $0.id == hovered }) {
                RuleMark(x: .value(strings("ping.seq"), s.id))
                    .foregroundStyle(Color.secondary.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        Tooltip(lines: ["#\(s.id)", s.rtt.map { strings.ms($0) } ?? strings("ping.noReply")])
                    }
            }
        }
        // Half a step of padding on each side keeps the end points off the
        // plot's edges.
        .chartXScale(domain: 0.5...(Double(lastX) + 0.5))
        .chartYScale(domain: 0...top)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(Viz.grid)
                AxisValueLabel {
                    if let v = value.as(Double.self) { Text("\(Int(v)) ms").font(.caption2) }
                }
            }
        }
        .chartXSelection(value: $hovered)
        .animation(restrained(reduceMotion), value: samples)
        .environment(\.layoutDirection, .leftToRight)
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(strings("ping.rtt"))
        .accessibilityValue(stats.avgMs.map { "\(strings("ping.avg")) \(strings.ms($0))" } ?? strings("ping.noReply"))
    }
}

/// A small floating value card (chart hover).
struct Tooltip: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                Text(line).font(i == 0 ? .caption2 : .caption.weight(.semibold))
                    .foregroundStyle(i == 0 ? Color.secondary : Color.primary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(WTColor.hairline))
    }
}

/// Min / avg / max / loss / jitter as one quiet row of figures.
struct PingFigures: View {
    let strings: DeviceStrings
    let stats: PingStats

    var body: some View {
        let d = strings
        HStack(spacing: 0) {
            figure(d("ping.min"), d.ms(stats.minMs))
            figure(d("ping.avg"), d.ms(stats.avgMs))
            figure(d("ping.max"), d.ms(stats.maxMs))
            figure(d("ping.jitter"), d.ms(stats.jitterMs))
            figure(d("ping.loss"), d.percent(stats.sent > 0 ? stats.lossPercent : nil), warn: stats.sent > 0 && stats.lossPercent > 0)
        }
    }

    private func figure(_ label: String, _ value: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.callout.weight(.semibold)).monospacedDigit()
                .contentTransition(.numericText())
            HStack(spacing: 3) {
                if warn { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Viz.serious) }
                Text(label)
            }
            .font(.caption).foregroundStyle(WTColor.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// One ping run, one echo at a time so the chart streams: from this Mac
/// through the tunnel, or from the hub. Never repeats on its own.
@MainActor
@Observable
final class PingRun {
    private(set) var samples: [PingSample] = []
    private(set) var running = false
    private(set) var error: String?
    private(set) var path: String?
    private(set) var expected = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    var stats: PingStats { PingStats.from(samples.map(\.rtt)) }
    var hasRun: Bool { !samples.isEmpty || running }

    func start(model: MainWindowModel, address: String, deviceID: String?, fromMac: Bool, count: Int) {
        task?.cancel()
        samples = []
        error = nil
        path = nil
        expected = count
        running = true
        task = Task { [weak self] in
            await self?.run(model: model, address: address, deviceID: deviceID, fromMac: fromMac, count: count)
            self?.running = false
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        running = false
    }

    private func run(model: MainWindowModel, address: String, deviceID: String?, fromMac: Bool, count: Int) async {
        if fromMac {
            for i in 1...max(1, count) {
                if Task.isCancelled { return }
                do {
                    let reply = try await model.controller.ping(ip: LaunchTargets.bareAddress(address), count: 1, timeoutMs: 1000)
                    let r = reply.results.first
                    samples.append(PingSample(id: i, rtt: (r?.received ?? 0) > 0 ? r?.avgMs : nil))
                    if let p = r?.path, !p.isEmpty { path = p }
                    if !reply.error.isEmpty { error = reply.error }
                } catch {
                    self.error = error.localizedDescription
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        } else {
            guard let api = model.deviceAPI, let deviceID else { return }
            do {
                var n = 0
                for try await event in try await api.hubPing(peerID: deviceID, count: count) where !event.isSummary {
                    if Task.isCancelled { return }
                    n += 1
                    samples.append(PingSample(id: event.sequence > 0 ? event.sequence : n, rtt: event.success ? event.rttMs : nil))
                    if !event.error.isEmpty && !event.success { error = event.error }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// The latency card: the streaming chart, the figures, and a run button.
/// Used by the device overview and the peer inspector.
struct LatencyCard: View {
    let model: MainWindowModel
    let run: PingRun
    let title: String
    let start: () -> Void
    var compact = false

    var body: some View {
        let d = model.deviceStrings
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if run.running {
                    ProgressView().controlSize(.small)
                    Button(d("ping.stop")) { run.stop() }.controlSize(.small)
                } else {
                    Button(run.hasRun ? model.mac("ping.again") : d("ping.start"), action: start).controlSize(.small)
                }
            }
            if run.hasRun {
                LatencyChart(samples: run.samples, strings: d, height: compact ? 110 : 140, expected: run.expected)
                PingFigures(strings: d, stats: run.stats)
                if let path = run.path {
                    Text(d("ping.path", ["path": path])).font(.caption).foregroundStyle(WTColor.textSecondary)
                }
            } else {
                Text(model.mac("ping.measure")).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: compact ? 40 : 60, alignment: .leading)
            }
            if let error = run.error {
                InlineError(message: d("ping.failed", ["error": error]), help: d("common.getHelp"))
            }
        }
        .padding(14)
        .background(WTColor.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WTColor.hairline))
    }
}

/// What failed, in one line, with Get help.
struct InlineError: View {
    let message: String
    let help: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Viz.critical)
            Text(message).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            WTGetHelpButton(help)
                .font(.subheadline)
        }
    }
}

// MARK: - Fleet uptime

/// One status of a day, with the shape and word that go with the colour.
enum UptimeStatus: String, CaseIterable {
    case operational, attention, degraded, noData

    static func of(_ bar: FleetUptimeBar) -> UptimeStatus {
        guard bar.hasData else { return .noData }
        switch bar.status {
        case "operational": return .operational
        case "attention": return .attention
        case "degraded": return .degraded
        default: return bar.score >= 0.99 ? .operational : (bar.score >= 0.9 ? .attention : .degraded)
        }
    }

    var color: Color {
        switch self {
        case .operational: return Viz.good
        case .attention: return Viz.warning
        case .degraded: return Viz.critical
        case .noData: return .clear
        }
    }

    var symbol: String {
        switch self {
        case .operational: return "checkmark.circle.fill"
        case .attention: return "exclamationmark.circle.fill"
        case .degraded: return "xmark.octagon.fill"
        case .noData: return "circle.dotted"
        }
    }

    var key: String { "uptime." + rawValue }
}

/// A day per bar: status colour, full height (a status strip, not a
/// magnitude), hollow when the day has no data; hover shows the day.
struct UptimeStrip: View {
    let bars: [FleetUptimeBar]
    let model: MainWindowModel
    var height: CGFloat = 34
    @State private var hovered: Date?

    var body: some View {
        let m = model.mac
        let d = model.deviceStrings
        VStack(alignment: .leading, spacing: 8) {
            Chart {
                ForEach(bars, id: \.slotStart) { bar in
                    let status = UptimeStatus.of(bar)
                    if status == .noData {
                        BarMark(x: .value("day", bar.slotStart, unit: .day), y: .value("v", 1), width: .ratio(0.72))
                            .foregroundStyle(Color.clear)
                            .annotation(position: .overlay) {
                                RoundedRectangle(cornerRadius: 2)
                                    .strokeBorder(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                            }
                    } else {
                        BarMark(x: .value("day", bar.slotStart, unit: .day), y: .value("v", 1), width: .ratio(0.72))
                            .foregroundStyle(status.color)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                            .opacity(hovered == nil || Calendar.current.isDate(hovered!, inSameDayAs: bar.slotStart) ? 1 : 0.55)
                    }
                }
                if let hovered, let bar = bars.first(where: { Calendar.current.isDate($0.slotStart, inSameDayAs: hovered) }) {
                    RuleMark(x: .value("day", bar.slotStart, unit: .day))
                        .foregroundStyle(.clear)
                        .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                            Tooltip(lines: tooltip(bar, m, d))
                        }
                }
            }
            .chartYScale(domain: 0...1)
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: max(1, bars.count / 4))) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true).font(.caption2)
                }
            }
            .chartXSelection(value: $hovered)
            .frame(height: height + 18)
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(m("overview.uptime"))
            // Legend: only the statuses that appear, each with its shape.
            HStack(spacing: 14) {
                ForEach(UptimeStatus.allCases.filter { s in bars.contains { UptimeStatus.of($0) == s } }, id: \.self) { s in
                    HStack(spacing: 4) {
                        Image(systemName: s.symbol).foregroundStyle(s == .noData ? Color.secondary : s.color)
                        Text(m(s.key))
                    }
                    .font(.caption).foregroundStyle(WTColor.textSecondary)
                }
            }
        }
    }

    private func tooltip(_ bar: FleetUptimeBar, _ m: MacStrings, _ d: DeviceStrings) -> [String] {
        let day = bar.slotStart.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        guard bar.hasData else { return [day, m("uptime.noData")] }
        return [day, d.percent(bar.score * 100) + " · " + m(UptimeStatus.of(bar).key),
                m("uptime.onlineOf", ["online": "\(bar.onlinePeers)", "total": "\(bar.totalPeers)"])]
    }
}

// MARK: - Traffic by device

/// The busiest devices by traffic since they connected: one series, so no
/// legend; names and values are direct labels in text colour.
struct TopTrafficBars: View {
    struct Item: Identifiable {
        let id: String
        let name: String
        let bytes: Int64
    }

    let items: [Item]
    let format: (Int64) -> String
    @State private var hovered: String?

    var body: some View {
        Chart(items) { item in
            BarMark(x: .value("bytes", item.bytes), y: .value("device", item.name), height: .fixed(10))
                .foregroundStyle(Viz.series1.opacity(hovered == nil || hovered == item.name ? 1 : 0.5))
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .annotation(position: .trailing, spacing: 6) {
                    Text(format(item.bytes)).font(.caption).monospacedDigit().foregroundStyle(WTColor.textSecondary)
                }
        }
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks { _ in
                AxisValueLabel().font(.caption).foregroundStyle(Color.primary)
            }
        }
        .chartYSelection(value: $hovered)
        .chartXScale(domain: 0...(Double(items.map(\.bytes).max() ?? 1) * 1.35))
        .frame(height: CGFloat(max(1, items.count)) * 24 + 4)
    }
}
#endif
