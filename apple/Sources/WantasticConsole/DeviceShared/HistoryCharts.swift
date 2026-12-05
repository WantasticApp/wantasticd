import Charts
import SwiftUI
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// History charts (DEVICE_PARITY.md): one value axis, thin lines, a hover
// rule with the values, a legend only for two series, system colours that
// follow light and dark. Data is what the device recorded (Wi-Fi) or the hub
// stored (cellular); nothing here polls.

struct HistoryPoint: Identifiable, Sendable {
    var id: String { series + "\(time.timeIntervalSince1970)" }
    let time: Date
    let value: Double
    let series: String
}

struct HistoryChart: View {
    let points: [HistoryPoint]
    let format: (Double) -> String
    @State private var hover: Date?

    /// Fixed order, fixed colours: the first series is always blue.
    /// The app's validated categorical pair (validate_palette.js: light on
    /// #FFFFFF and dark on #1C1C1E both pass), the same as the Mac charts.
    private static let palette: [Color] = [.wt(0x2A78D6, 0x3987E5), .wt(0xEB6834, 0xD95926)]

    var body: some View {
        let names = points.reduce(into: [String]()) { if !$0.contains($1.series) { $0.append($1.series) } }
        let few = points.count / max(names.count, 1) <= 40
        Chart {
            ForEach(points) { p in
                LineMark(x: .value("Time", p.time), y: .value("Value", p.value))
                    .foregroundStyle(by: .value("Series", p.series))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                if few {
                    PointMark(x: .value("Time", p.time), y: .value("Value", p.value))
                        .foregroundStyle(by: .value("Series", p.series))
                        .symbolSize(12)
                }
            }
            if let hover, let at = nearest(to: hover) {
                RuleMark(x: .value("Time", at))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, alignment: .center, spacing: 4,
                                overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        tooltip(at: at, names: names)
                    }
            }
        }
        .chartForegroundStyleScale(domain: names, range: Array(Self.palette.prefix(max(names.count, 1))))
        .chartLegend(names.count >= 2 ? .visible : .hidden)
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                AxisValueLabel { if let v = value.as(Double.self) { Text(format(v)) } }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
        .chartXSelection(value: $hover)
        .frame(height: 170)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .combine)
    }

    private func nearest(to date: Date) -> Date? {
        points.min { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }?.time
    }

    private func tooltip(at time: Date, names: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(time.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
            ForEach(names, id: \.self) { name in
                if let p = points.first(where: { $0.series == name && $0.time == time }) {
                    Text(names.count > 1 ? "\(name): \(format(p.value))" : format(p.value))
                        .font(.caption.weight(.semibold)).monospacedDigit()
                }
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(.regularMaterial))
    }
}

// MARK: - Wi-Fi (device-recorded history blocks)

public struct WiFiHistorySection: View {
    let rows: WiFiHistoryRows
    let d: DeviceStrings
    @State private var radioMetric = "stations"
    @State private var stationID: String?
    @State private var stationMetric = "signal"

    public init(rows: WiFiHistoryRows, d: DeviceStrings) {
        self.rows = rows
        self.d = d
    }

    public var body: some View {
        MacSection(d("m.hist.wifi")) {
            ForEach(Array(rows.radios.enumerated()), id: \.element.id) { i, row in
                if i > 0 { RowDivider() }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(row.name).font(.body.weight(.medium))
                        Spacer()
                        Picker(d("m.hist.metric"), selection: $radioMetric) {
                            Text(d("m.hist.stations")).tag("stations")
                            Text(d("m.hist.utilization")).tag("utilization")
                            Text(d("m.hist.throughput")).tag("throughput")
                            Text(d("m.hist.noise")).tag("noise")
                            Text(d("m.hist.latency")).tag("latency")
                        }
                        .labelsHidden().fixedSize()
                    }
                    chart(row.history, metric: radioMetric)
                }
                .padding(14)
            }
            if !rows.stations.isEmpty {
                if !rows.radios.isEmpty { RowDivider() }
                let selected = rows.stations.first { $0.id == stationID } ?? rows.stations[0]
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker(d("m.hist.station"), selection: Binding(get: { selected.id }, set: { stationID = $0 })) {
                            ForEach(rows.stations) { Text($0.name).tag($0.id) }
                        }
                        .frame(maxWidth: 260)
                        Spacer()
                        Picker(d("m.hist.metric"), selection: $stationMetric) {
                            Text(d("m.hist.signal")).tag("signal")
                            Text(d("m.hist.rate")).tag("rate")
                            Text(d("m.hist.throughput")).tag("throughput")
                            Text(d("m.hist.latency")).tag("latency")
                        }
                        .labelsHidden().fixedSize()
                    }
                    chart(selected.history, metric: stationMetric)
                }
                .padding(14)
            }
        }
    }

    @ViewBuilder
    private func chart(_ h: WiFiHistory, metric: String) -> some View {
        let spec = Self.spec(metric, d)
        let points = spec.series.flatMap { name, m, scale in
            h.series(m).map { HistoryPoint(time: $0.time, value: $0.value * scale, series: name) }
        }
        if points.isEmpty {
            Text(d("m.hist.none")).font(.subheadline).foregroundStyle(WTColor.textSecondary).frame(height: 60)
        } else {
            HistoryChart(points: points, format: spec.format)
        }
    }

    /// Series (name, metric, scale) and value format of each choice.
    static func spec(_ metric: String, _ d: DeviceStrings) -> (series: [(String, WiFiMetric, Double)], format: (Double) -> String) {
        let mbps: (Double) -> String = { String(format: $0 < 10 ? "%.1f Mbit/s" : "%.0f Mbit/s", $0) }
        switch metric {
        case "utilization": return ([(d("m.hist.utilization"), .channelUtilization, 1)], { String(format: "%.0f %%", $0) })
        case "throughput": return ([(d("m.hist.down"), .downlink, 0.001), (d("m.hist.up"), .uplink, 0.001)], mbps)
        case "noise": return ([(d("m.hist.noise"), .noise, 1)], { String(format: "%.0f dBm", $0) })
        case "latency": return ([(d("m.hist.latency"), .latencyAvg, 0.001)], { String(format: $0 < 10 ? "%.1f ms" : "%.0f ms", $0) })
        case "signal": return ([(d("m.hist.signal"), .signal, 1)], { String(format: "%.0f dBm", $0) })
        case "rate": return ([(d("m.hist.tx"), .txRate, 0.001), (d("m.hist.rx"), .rxRate, 0.001)], mbps)
        default: return ([(d("m.hist.stations"), .stationCount, 1)], { String(format: "%.0f", $0) })
        }
    }
}

// MARK: - Cellular (hub-stored signal history)

public struct CellularHistorySection: View {
    let device: Peer
    let page: DevicePageModel
    let d: DeviceStrings
    @State private var tower: CellularTowerView?
    @State private var loaded = false
    @State private var error: String?
    @State private var metric = "rsrp"

    public init(device: Peer, page: DevicePageModel, d: DeviceStrings) {
        self.device = device
        self.page = page
        self.d = d
    }

    public var body: some View {
        Group {
            if let error {
                ErrorCard(title: d("m.hist.cellFailed"), message: writeErrorText(error, d), retryTitle: d("state.tryAgain"),
                          helpTitle: d("common.getHelp")) { Task { await load() } }
            } else if let tower {
              VStack(alignment: .leading, spacing: DSScale.sectionGap) {
                // The tower card, its map and the neighbour cells come from
                // the same GetTenantCellularTower reply (DEVICE_PARITY.md).
                CellTowerCard(tower: tower, d: d)
                if !tower.history.isEmpty {
                MacSection(d("m.hist.cellular")) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text([tower.rat, tower.band, tower.pci.map { "PCI \($0)" }, tower.cellID.map { "Cell \($0)" }]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(WTColor.textSecondary)
                            Spacer()
                            Picker(d("m.hist.metric"), selection: $metric) {
                                Text("RSRP").tag("rsrp"); Text("RSRQ").tag("rsrq"); Text("SINR").tag("sinr"); Text("RSSI").tag("rssi")
                            }
                            .pickerStyle(.segmented).labelsHidden().fixedSize()
                        }
                        let points = tower.history.compactMap { s -> HistoryPoint? in
                            let v: Double? = metric == "rsrq" ? s.rsrq : metric == "sinr" ? s.sinr : metric == "rssi" ? s.rssi : s.rsrp
                            return v.map { HistoryPoint(time: s.time, value: $0, series: metric.uppercased()) }
                        }
                        if points.isEmpty {
                            Text(d("m.hist.none")).font(.subheadline).foregroundStyle(WTColor.textSecondary).frame(height: 60)
                        } else {
                            HistoryChart(points: points, format: { String(format: "%.0f %@", $0, metric == "sinr" || metric == "rsrq" ? "dB" : "dBm") })
                        }
                    }
                    .padding(14)
                }
                }
              }
            }
        }
        .task(id: device.publicKey) { if !loaded { await load() } }
    }

    private func load() async {
        loaded = true
        do {
            tower = try await page.deviceAPI.cellularTower(peerID: device.publicKey)
            error = nil
        } catch DeviceAPIError.unsupported {
            error = nil
        } catch {
            self.error = DevicePageModelMessage.text(error)
        }
    }
}
