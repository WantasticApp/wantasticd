#if os(macOS)
import MapKit
import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticControl
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

/// The selected tab's content (section 5.2). Every tab reads the one parsed
/// snapshot: a tab switch makes no call.
struct DeviceTabContent: View {
    let model: MainWindowModel
    let device: Peer
    let page: DevicePageModel
    let detail: DeviceDetailStore?
    @Binding var tool: ToolSheet?

    var body: some View {
        let data = page.data ?? DeviceData()
        let d = model.deviceStrings
        switch page.selectedTab {
        case .overview: OverviewTab(model: model, device: device, data: data, stats: detail?.stats.value)
        case .interfaces: InterfacesTab(strings: d, rows: data.interfaces)
        case .wifi:
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                WiFiTab(strings: d, wifi: data.wifi)
                if !data.wifiStations.isEmpty { StationMetricsSection(stations: data.wifiStations, d: d) }
                if !data.wifiHistory.isEmpty { WiFiHistorySection(rows: data.wifiHistory, d: d) }
            }
        case .cellular:
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                CellularTab(strings: d, cellular: data.cellular)
                if let fix = data.cellular.gnss {
                    GNSSMapCard(latitude: fix.latitude, longitude: fix.longitude, source: fix.source, d: d)
                }
                CellularHistorySection(device: device, page: page, d: d)
            }
        case .lan: LanTab(strings: d, rows: data.lan)
        case .users: UsersTab(strings: d, users: data.users)
        case .firewall: FirewallTab(strings: d, firewall: data.firewall)
        case .routes: RoutesTab(strings: d, rows: data.routes)
        case .dns: DNSTab(strings: d, dns: data.dns)
        case .information: InformationTab(model: model, device: device, detail: detail)
        case .tools: ToolsTab(model: model, device: device, report: data.remote, tool: $tool)
        // The management tabs are shared with iOS (WantasticConsole/DeviceShared).
        case .settings: DeviceSettingsTab(d: d, device: device, page: page)
        case .dataModel: DataModelTab(d: d, page: page)
        case .backups: BackupsTab(d: d, device: device, page: page)
        case .routeros: RouterOSTab(d: d, device: device, page: page)
        case .fiber: FiberTab(d: d, device: device, page: page)
        case .links: LinksTab(d: d, device: device, page: page)
        case .easyMesh: EasyMeshTab(d: d, device: device, page: page)
        case .wantasticMesh: WantasticMeshTab(d: d, device: device, page: page)
        }
    }
}

/// "This device doesn't report this information."
struct NoDataView: View {
    let strings: DeviceStrings
    var body: some View {
        ContentUnavailableView(strings("state.noData"), systemImage: "tray")
            .frame(minHeight: 160)
    }
}

// MARK: - Overview

struct OverviewTab: View {
    let model: MainWindowModel
    let device: Peer
    let data: DeviceData
    let stats: PeerStats?
    @Environment(\.narrowPage) private var narrow

    var body: some View {
        let d = model.deviceStrings
        let sys = data.system
        let peer = model.tunnelPeer(publicKey: device.publicKey)
        VStack(alignment: .leading, spacing: MacScale.sectionGap) {
            if narrow {
                VStack(alignment: .leading, spacing: 12) { summary(sys, peer, stats, d) }
            } else {
                HStack(alignment: .top, spacing: 12) { summary(sys, peer, stats, d) }
            }
            LatencyCard(model: model, run: model.devicePing(device.id), title: d("ov.latency")) {
                let access = model.directAccess(publicKey: device.publicKey, name: device.displayName,
                                                address: device.assignedIp, online: device.isOnline)
                model.devicePing(device.id).start(model: model, address: device.assignedIp, deviceID: device.id,
                                                  fromMac: access == .ok, count: 10)
            }
            if sys.cpuPercent != nil || sys.memoryUsedFraction != nil || !sys.volumes.isEmpty || sys.temperatureC != nil {
                MacSection(d("ov.health")) {
                    let rows = healthRows(sys, d)
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                        if i > 0 { RowDivider() }
                        row
                    }
                }
            }
            if let speed = sys.speedTest {
                VStack(alignment: .leading, spacing: 6) {
                    MacSection(d("ov.speedTest")) {
                        HStack(spacing: 8) {
                            WTMiniTile(value: d.bitrate(speed.downloadBps), label: d("ov.download"))
                            WTMiniTile(value: d.bitrate(speed.uploadBps), label: d("ov.upload"))
                            WTMiniTile(value: d.ms(speed.latencyMs), label: d("ov.latency"))
                        }
                        .padding(12)
                    }
                    Text([d("ov.speedTestNote"), speed.observedAt.map { d.relative($0) }].compactMap { $0 }.joined(separator: " "))
                        .font(.footnote).foregroundStyle(WTColor.textSecondary).padding(.horizontal, 4)
                }
            }
            // Side by side when both fit, else stacked (values never truncate).
            if narrow {
                VStack(alignment: .leading, spacing: MacScale.sectionGap) { identityAndAddresses(sys, d) }
            } else {
                HStack(alignment: .top, spacing: MacScale.sectionGap) { identityAndAddresses(sys, d) }
            }
            if let loc = sys.location {
                MacSection(d("ov.location")) {
                    let coord = CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)
                    Map(initialPosition: .region(MKCoordinateRegion(center: coord, latitudinalMeters: 4000,
                                                                    longitudinalMeters: 4000))) {
                        Marker(device.displayName, coordinate: coord)
                    }
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: MacScale.cardRadius))
                }
            }
            RemoteAccessCard(model: model, device: device, report: data.remote)
        }
    }

    @ViewBuilder private func summary(_ sys: DeviceSystem, _ peer: PeerInfo?, _ stats: PeerStats?, _ d: DeviceStrings) -> some View {
                // The one strong tile: is the device up.
                WTSummaryTile(symbol: device.isOnline ? "checkmark.circle" : "moon.zzz", value: device.isOnline ? d("header.online") : d("header.offline"),
                              label: d("ov.status"),
                              caption: device.isOnline ? peer.map { model.strings(PeerBadge.of($0).titleKey) } : d.relative(device.lastSeen),
                              tint: device.isOnline ? .direct : .exitOff, minHeight: MacScale.tileMinHeightCaption)
                    .frame(maxWidth: 220)
                // Only the figures the device reports.
                QuietFigures(items: (sys.uptimeSeconds == nil ? [] : [(d("ov.uptime"), d.duration(seconds: sys.uptimeSeconds), nil)]) + [
                    (d("ov.traffic"), d.bytes(stats.map { $0.rxBytes + $0.txBytes }),
                     stats.map { "↓ \(d.bytes($0.rxBytes))  ↑ \(d.bytes($0.txBytes))" }),
                ])
                }

    @ViewBuilder private func identityAndAddresses(_ sys: DeviceSystem, _ d: DeviceStrings) -> some View {
                MacSection(d("ov.identity")) {
                    ValueRow(label: d("ov.manufacturer"), value: sys.manufacturer ?? "—")
                    RowDivider()
                    ValueRow(label: d("ov.model"), value: sys.model ?? device.fingerprint?.model.nilIfEmpty ?? "—")
                    RowDivider()
                    ValueRow(label: d("ov.software"), value: sys.softwareVersion ?? device.fingerprint?.summary.nilIfEmpty ?? "—")
                    RowDivider()
                    ValueRow(label: d("ov.hardware"), value: sys.hardwareVersion ?? "—")
                    RowDivider()
                    ValueRow(label: d("ov.serial"), value: sys.serialNumber ?? "—", mono: true, copyable: sys.serialNumber != nil)
                }
                MacSection(d("ov.addresses")) {
                    ValueRow(label: d("ov.vpnIP"), value: device.assignedIp.nilIfEmpty ?? "—", mono: true, copyable: true)
                    RowDivider()
                    ValueRow(label: d("ov.publicIP"), value: device.endpoint.nilIfEmpty ?? "—", mono: true,
                             copyable: !device.endpoint.isEmpty)
                    RowDivider()
                    ValueRow(label: d("ov.hostname"), value: sys.hostname ?? "—")
                    ForEach(data.interfaces.filter { !$0.ipv4.isEmpty && $0.name != "lo" }.prefix(4)) { i in
                        RowDivider()
                        ValueRow(label: i.name, value: i.ipv4.joined(separator: ", "), mono: true, copyable: true)
                    }
                }
                }

    private func healthRows(_ sys: DeviceSystem, _ d: DeviceStrings) -> [AnyView] {
        var rows: [AnyView] = []
        if let cpu = sys.cpuPercent { rows.append(AnyView(usage(d("ov.cpu"), cpu / 100, d.percent(cpu)))) }
        if let mem = sys.memoryUsedFraction { rows.append(AnyView(usage(d("ov.memory"), mem, d.percent(mem * 100)))) }
        if let t = sys.temperatureC {
            // 0–100 °C on the bar; warm above 70, hot above 85.
            rows.append(AnyView(usage(model.mac("ov.temperature"), min(1, max(0, t / 100)),
                                      t.formatted(.number.precision(.fractionLength(0))) + " °C",
                                      warnAt: 0.7, dangerAt: 0.85)))
        }
        for v in sys.volumes {
            rows.append(AnyView(usage("\(d("ov.storage")) \(v.mountPoint)", v.fraction, d.percent(v.fraction * 100))))
        }
        return rows
    }

    private func usage(_ label: String, _ fraction: Double, _ text: String, warnAt: Double = 0.75,
                       dangerAt: Double = 0.9) -> some View {
        HStack(spacing: 12) {
            Text(label).frame(width: 150, alignment: .leading)
            UsageBar(fraction: fraction, warnAt: warnAt, dangerAt: dangerAt)
            HStack(spacing: 3) {
                if fraction > warnAt {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(fraction > dangerAt ? Viz.critical : Viz.serious)
                }
                Text(text).monospacedDigit().foregroundStyle(WTColor.textSecondary)
            }
            .frame(width: 76, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

// MARK: - Interfaces

struct InterfacesTab: View {
    let strings: DeviceStrings
    let rows: [DeviceInterface]

    var body: some View {
        let d = strings
        if rows.isEmpty {
            NoDataView(strings: d)
        } else {
            Table(rows) {
                TableColumn(d("if.name")) { r in
                    HStack(spacing: 6) {
                        Image(systemName: r.isUp == false ? "circle" : "circle.fill")
                            .font(.system(size: 7)).foregroundStyle(r.isUp == false ? WTColor.textSecondary : WTTint.direct.text)
                        Text(r.name).fontWeight(.medium)
                    }
                }
                .width(min: 90, ideal: 120)
                TableColumn(d("if.status")) { r in Text(r.status ?? (r.enabled == true ? d("common.on") : "—")) }
                    .width(min: 50, ideal: 70)
                TableColumn(d("if.ipv4")) { r in ltrText(r.ipv4.joined(separator: ", ").nilIfEmpty ?? "—").font(.body.monospaced()) }
                    .width(min: 100, ideal: 150)
                TableColumn(d("if.mac")) { r in ltrText(r.mac ?? "—").font(.body.monospaced()) }
                    .width(min: 100, ideal: 140)
                TableColumn(d("if.speed")) { r in Text(r.speedMbps.map { d.ltr("\($0) Mbit/s") } ?? "—") }
                    .width(min: 60, ideal: 90)
                TableColumn(d("if.traffic")) { r in
                    Text(r.rxBytes == nil && r.txBytes == nil ? "—" : "\(d.bytes(r.rxBytes)) / \(d.bytes(r.txBytes))")
                        .monospacedDigit()
                }
                .width(min: 100, ideal: 140)
                TableColumn(d("if.rate")) { r in
                    Text(r.rxRate == nil ? "—" : "↓ \(d.bitrate(r.rxRate)) ↑ \(d.bitrate(r.txRate))").monospacedDigit()
                }
                .width(min: 100, ideal: 150)
            }
            .frame(minHeight: CGFloat(min(rows.count, 14)) * 30 + 48)
            .clipShape(RoundedRectangle(cornerRadius: MacScale.cardRadius))
        }
    }
}

// MARK: - Wi-Fi

struct WiFiTab: View {
    let strings: DeviceStrings
    let wifi: WiFiState

    var body: some View {
        let d = strings
        if wifi.isEmpty {
            NoDataView(strings: d)
        } else {
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                if !wifi.radios.isEmpty {
                    MacSection(d("wifi.radios")) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 12)], spacing: 12) {
                            ForEach(wifi.radios) { r in radioCard(r) }
                        }
                        .padding(12)
                    }
                }
                if !wifi.ssids.isEmpty {
                    MacSection(d("wifi.ssids")) {
                        ForEach(Array(wifi.ssids.enumerated()), id: \.element.id) { i, s in
                            if i > 0 { RowDivider(inset: 48) }
                            MacRow(s.ssid, detail: [s.radio, s.bssid.map { d.ltr($0) }, s.hidden == true ? d("wifi.hidden") : nil]
                                .compactMap { $0 }.joined(separator: " · "),
                                   symbol: "wifi", tint: s.enabled == false ? .exitOff : .exit) {
                                StatusWord(text: s.status ?? (s.enabled == false ? d("common.off") : d("common.on")),
                                           online: s.enabled != false && (s.status ?? "Up").lowercased() == "up")
                            }
                        }
                    }
                }
                MacSection(d("wifi.stations")) {
                    if wifi.stations.isEmpty {
                        Text(d("wifi.noStations")).foregroundStyle(WTColor.textSecondary).padding(14)
                    } else {
                        Table(wifi.stations) {
                            TableColumn(d("lan.mac")) { s in ltrText(s.mac).font(.body.monospaced()) }
                                .width(min: 120, ideal: 140)
                            TableColumn(d("wifi.ssid")) { s in Text(s.ssid ?? "—") }
                            TableColumn(d("wifi.signal")) { s in
                                HStack(spacing: 6) {
                                    SignalBars(bars: s.bars)
                                    Text(s.signal.map { d.ltr("\($0) dBm") } ?? "—").monospacedDigit()
                                }
                            }
                            .width(min: 90, ideal: 110)
                            TableColumn(d("wifi.rate")) { s in
                                Text(s.downRateKbps.map { d.bitrate(Double($0) * 1000) } ?? "—").monospacedDigit()
                            }
                            TableColumn(d("wifi.standard")) { s in Text(s.standard ?? "—") }
                            TableColumn(d("if.traffic")) { s in
                                Text("\(d.bytes(s.rxBytes)) / \(d.bytes(s.txBytes))").monospacedDigit()
                            }
                        }
                        .frame(minHeight: CGFloat(min(wifi.stations.count, 12)) * 30 + 48)
                    }
                }
            }
        }
    }

    private func radioCard(_ r: WiFiRadio) -> some View {
        let d = strings
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                WTIconCircle("antenna.radiowaves.left.and.right", tint: r.enabled == false ? .exitOff : .relay, size: MacScale.cardIcon)
                VStack(alignment: .leading) {
                    Text(r.band ?? r.name).font(.headline)
                    Text(r.name).font(.caption).foregroundStyle(WTColor.textSecondary)
                }
                Spacer()
                StatusWord(text: r.status ?? "—", online: (r.status ?? "").lowercased() == "up")
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                row(d("wifi.channel"), r.channel.map { "\($0)" + (r.autoChannel == true ? " (\(d("common.auto")))" : "") })
                row(d("wifi.width"), r.bandwidth)
                row(d("wifi.standard"), r.standards)
                row(d("wifi.power"), r.txPower)
                row(d("wifi.noise"), r.noise.map { d.ltr("\($0) dBm") })
                row(d("wifi.utilisation"), r.utilisation.map { d.percent($0) })
                row(d("wifi.stationCount"), r.stations.map { "\($0)" })
            }
            .font(.subheadline)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: MacScale.tileRadius))
    }

    private func row(_ label: String, _ value: String?) -> some View {
        GridRow {
            Text(label).foregroundStyle(WTColor.textSecondary)
            Text(value ?? "—").monospacedDigit()
        }
    }
}

// MARK: - Cellular

struct CellularTab: View {
    let strings: DeviceStrings
    let cellular: CellularState

    var body: some View {
        let d = strings
        if cellular.isEmpty {
            NoDataView(strings: d)
        } else {
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                ForEach(cellular.modems) { m in
                    Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                        GridRow {
                            WTSummaryTile(symbol: "antenna.radiowaves.left.and.right", value: m.technology ?? "—",
                                          label: d("cell.technology"), caption: m.networkOperator, tint: .exit)
                            WTSummaryTile(symbol: "cellularbars", value: m.rsrp.map { d.ltr(String(format: "%.0f dBm", $0)) } ?? "—",
                                          label: "RSRP", caption: m.bars.map { String(repeating: "▮", count: $0) + String(repeating: "▯", count: 4 - $0) },
                                          tint: .relay)
                            WTSummaryTile(symbol: "waveform", value: m.sinr.map { d.ltr(String(format: "%.1f dB", $0)) } ?? "—",
                                          label: "SINR", caption: m.rsrq.map { d.ltr(String(format: "RSRQ %.1f dB", $0)) }, tint: .direct)
                            WTSummaryTile(symbol: "dot.radiowaves.up.forward", value: m.band ?? "—", label: d("cell.band"),
                                          caption: m.cellID.map { "\(d("cell.cell")) \($0)" }, tint: .devices)
                        }
                    }
                    MacSection(m.name) {
                        ValueRow(label: d("cell.modem"), value: [m.manufacturer, m.model].compactMap { $0 }.joined(separator: " ").nilIfEmpty ?? "—")
                        RowDivider()
                        ValueRow(label: d("if.status"), value: m.status ?? "—")
                        RowDivider()
                        ValueRow(label: d("cell.apn"), value: m.apn ?? "—", mono: true)
                        RowDivider()
                        ValueRow(label: d("if.ipv4"), value: m.ipv4 ?? "—", mono: true, copyable: m.ipv4 != nil)
                        RowDivider()
                        ValueRow(label: d("cell.imei"), value: m.imei ?? "—", mono: true, copyable: m.imei != nil)
                        RowDivider()
                        ValueRow(label: d("cell.temperature"), value: m.temperatureC.map { d.ltr(String(format: "%.0f °C", $0)) } ?? "—")
                        RowDivider()
                        ValueRow(label: d("ov.traffic"), value: "↓ \(d.bytes(m.rxBytes))  ↑ \(d.bytes(m.txBytes))")
                    }
                    if !m.carriers.isEmpty {
                        MacSection(d("cell.carriers")) {
                            Table(m.carriers) {
                                TableColumn(d("cell.role")) { c in Text(c.role ?? "—") }
                                TableColumn(d("cell.technology")) { c in Text(c.rat ?? "—") }
                                TableColumn(d("cell.band")) { c in Text(c.band ?? "—") }
                                TableColumn("PCI") { c in Text(c.pci.map { "\($0)" } ?? "—").monospacedDigit() }
                                TableColumn("RSRP") { c in Text(c.rsrp.map { String(format: "%.0f", $0) } ?? "—").monospacedDigit() }
                                TableColumn("RSRQ") { c in Text(c.rsrq.map { String(format: "%.1f", $0) } ?? "—").monospacedDigit() }
                                TableColumn("SINR") { c in Text(c.sinr.map { String(format: "%.1f", $0) } ?? "—").monospacedDigit() }
                            }
                            .frame(minHeight: CGFloat(m.carriers.count) * 30 + 48)
                        }
                    }
                }
                if let loc = cellular.gnss {
                    MacSection(d("cell.location")) {
                        ValueRow(label: d("ov.location"), value: String(format: "%.5f, %.5f", loc.latitude, loc.longitude),
                                 mono: true, copyable: true)
                    }
                }
            }
        }
    }
}

// MARK: - LAN, Users, Firewall, Routes, DNS (Phase 1b, read only)

struct LanTab: View {
    let strings: DeviceStrings
    let rows: [LanNeighbor]

    var body: some View {
        let d = strings
        if rows.isEmpty {
            NoDataView(strings: d)
        } else {
            MacSection(d("lan.title")) {
                Table(rows) {
                    TableColumn(d("lan.host")) { r in
                        HStack(spacing: 4) {
                            if r.isGateway { Image(systemName: "arrow.triangle.branch").help(d("lan.gateway")) }
                            Text(r.hostname ?? "—")
                        }
                    }
                    TableColumn(d("lan.address")) { r in ltrText(r.ipv4 ?? r.ipv6 ?? "—").font(.body.monospaced()) }
                    TableColumn(d("lan.mac")) { r in ltrText(r.mac ?? "—").font(.body.monospaced()) }
                    TableColumn(d("lan.vendor")) { r in Text(r.vendor ?? "—") }
                    TableColumn(d("lan.interface")) { r in Text(r.interface ?? "—") }
                    TableColumn(d("lan.lastSeen")) { r in
                        Text(r.reachable == true ? d("lan.reachable") : d.relative(r.lastSeen)).foregroundStyle(WTColor.textSecondary)
                    }
                }
                .frame(minHeight: CGFloat(min(rows.count, 16)) * 30 + 48)
            }
        }
    }
}

struct UsersTab: View {
    let strings: DeviceStrings
    let users: OSUsersState

    var body: some View {
        let d = strings
        if !users.isPresent {
            NoDataView(strings: d)
        } else {
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                MacSection(d("users.accounts")) {
                    ForEach(Array(users.accounts.filter { !$0.hidden }.enumerated()), id: \.element.id) { i, a in
                        if i > 0 { RowDivider(inset: 48) }
                        MacRow(a.fullName ?? a.name,
                               detail: [a.fullName != nil ? a.name : nil, a.administrator ? d("users.admin") : d("users.standard"),
                                        a.lastLogon.map { "\(d("users.lastLogon")) \(d.relative($0))" }].compactMap { $0 }.joined(separator: " · "),
                               symbol: a.administrator ? "person.badge.key.fill" : "person.fill",
                               tint: a.enabled ? (a.administrator ? .exit : .devices) : .exitOff) {
                            if !a.enabled { WTStatusCapsule(d("users.disabled"), tint: .exitOff) }
                            if a.loggedIn { WTStatusCapsule(d("users.loggedIn"), tint: .direct) }
                        }
                    }
                }
                if !users.sessions.isEmpty {
                    MacSection(d("users.sessions")) {
                        Table(users.sessions) {
                            TableColumn(d("users.accounts")) { s in Text(s.account) }
                            TableColumn(d("users.type")) { s in Text(s.type ?? "—") }
                            TableColumn(d("users.client")) { s in ltrText(s.client ?? "—") }
                            TableColumn(d("users.since")) { s in Text(d.relative(s.loginTime)) }
                        }
                        .frame(minHeight: CGFloat(users.sessions.count) * 30 + 48)
                    }
                }
                Text(d("users.viewOnly")).font(.footnote).foregroundStyle(WTColor.textSecondary)
            }
        }
    }
}

struct FirewallTab: View {
    let strings: DeviceStrings
    let firewall: FirewallState

    var body: some View {
        let d = strings
        if !firewall.isPresent {
            NoDataView(strings: d)
        } else {
            MacSection(d("fw.firewall")) {
                ValueRow(label: d("fw.firewall"), value: onOff(firewall.enabled), symbol: "flame", tint: firewall.enabled == true ? .direct : .exitOff)
                RowDivider(inset: 48)
                ValueRow(label: d("fw.type"), value: firewall.type ?? "—", symbol: "list.bullet", tint: .devices)
                RowDivider(inset: 48)
                ValueRow(label: d("fw.config"), value: firewall.config ?? "—", symbol: "slider.horizontal.3", tint: .devices)
                RowDivider(inset: 48)
                ValueRow(label: d("fw.nat"), value: onOff(firewall.natEnabled), symbol: "arrow.left.arrow.right", tint: .relay)
                RowDivider(inset: 48)
                ValueRow(label: d("fw.portMappings"), value: "\(firewall.portMappings)", symbol: "arrow.turn.down.right", tint: .exit)
            }
        }
    }

    private func onOff(_ value: Bool?) -> String {
        guard let value else { return "—" }
        return value ? strings("common.on") : strings("common.off")
    }
}

struct RoutesTab: View {
    let strings: DeviceStrings
    let rows: [RouteRow]

    var body: some View {
        let d = strings
        if rows.isEmpty {
            NoDataView(strings: d)
        } else {
            Table(rows) {
                TableColumn(d("rt.destination")) { r in ltrText(r.destination).font(.body.monospaced()) }
                TableColumn(d("rt.gateway")) { r in ltrText(r.gateway ?? "—").font(.body.monospaced()) }
                TableColumn(d("rt.interface")) { r in Text(r.interface ?? "—") }
                TableColumn(d("rt.metric")) { r in Text(r.metric.map { "\($0)" } ?? "—").monospacedDigit() }
                TableColumn(d("rt.origin")) { r in Text(r.origin ?? "—") }
            }
            .frame(minHeight: CGFloat(min(rows.count, 16)) * 30 + 48)
            .clipShape(RoundedRectangle(cornerRadius: MacScale.cardRadius))
        }
    }
}

struct DNSTab: View {
    let strings: DeviceStrings
    let dns: DNSState

    var body: some View {
        let d = strings
        if !dns.isPresent {
            NoDataView(strings: d)
        } else {
            VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                if !dns.servers.isEmpty {
                    MacSection(d("dns.servers")) {
                        ForEach(Array(dns.servers.enumerated()), id: \.offset) { i, s in
                            if i > 0 { RowDivider() }
                            ValueRow(label: "\(i + 1)", value: s, mono: true, copyable: true)
                        }
                    }
                }
                if !dns.leases.isEmpty {
                    MacSection(d("dns.leases")) {
                        Table(dns.leases) {
                            TableColumn(d("dns.host")) { l in Text(l.hostname ?? "—") }
                            TableColumn(d("dns.address")) { l in ltrText(l.ip).font(.body.monospaced()) }
                            TableColumn(d("dns.mac")) { l in ltrText(l.mac ?? "—").font(.body.monospaced()) }
                        }
                        .frame(minHeight: CGFloat(min(dns.leases.count, 14)) * 30 + 48)
                    }
                }
            }
        }
    }
}

// MARK: - Information (today's native device detail)

struct InformationTab: View {
    let model: MainWindowModel
    let device: Peer
    let detail: DeviceDetailStore?
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmRemove = false

    var body: some View {
        let c = model.consoleStrings
        let current = detail?.peer.value ?? device
        let canWrite = !current.isShared || current.viewerCanWrite
        let isThisMac = detail?.isThisMac ?? false
        VStack(alignment: .leading, spacing: MacScale.sectionGap) {
            MacSection(c("detail.info")) {
                ValueRow(label: c("devices.name"), value: current.displayName)
                RowDivider()
                ValueRow(label: c("detail.vpnIP"), value: current.assignedIp.nilIfEmpty ?? "—", mono: true, copyable: true)
                RowDivider()
                ValueRow(label: c("detail.endpoint"), value: current.endpoint.nilIfEmpty ?? "—", mono: true, copyable: !current.endpoint.isEmpty)
                RowDivider()
                ValueRow(label: c("detail.country"), value: current.endpointCountryName.nilIfEmpty ?? "—")
                RowDivider()
                ValueRow(label: c("detail.client"), value: current.clientType.nilIfEmpty ?? "—")
                RowDivider()
                ValueRow(label: c("detail.os"), value: current.fingerprint?.summary.nilIfEmpty ?? "—")
                RowDivider()
                ValueRow(label: c("detail.added"), value: current.createdAt.map { c.date($0) } ?? "—")
                RowDivider()
                ValueRow(label: c("detail.lastSeen"), value: current.isOnline ? model.deviceStrings("header.online") : (current.lastSeen.map { c.relative($0) } ?? "—"))
                RowDivider()
                ValueRow(label: c("detail.publicKey"), value: current.publicKey, mono: true, copyable: true)
                if !current.tags.isEmpty {
                    RowDivider()
                    ValueRow(label: c("devices.col.tags"), value: current.tags.joined(separator: ", "))
                }
            }
            if let detail {
                MacSection(c("detail.notes")) {
                    VStack(alignment: .leading, spacing: 8) {
                        if detail.editingNotes {
                            TextEditor(text: Binding(get: { detail.notesDraft }, set: { detail.notesDraft = $0 }))
                                .frame(minHeight: 80)
                                .font(.body)
                            HStack {
                                Button(c("common.cancel")) { detail.editingNotes = false }
                                Button(c("common.save")) { Task { await detail.saveNotes() } }
                                    .wtProminentButton()
                                    .disabled(detail.savingNotes)
                            }
                        } else {
                            Text(current.notes.nilIfEmpty ?? c("detail.notesEmpty"))
                                .foregroundStyle(current.notes.isEmpty ? WTColor.textSecondary : Color.primary)
                                .textSelection(.enabled)
                            if canWrite {
                                Button(c("common.edit")) { detail.editingNotes = true }
                            }
                        }
                    }
                    .padding(14)
                }
                if canWrite {
                    MacSection(c("detail.tools")) {
                        Toggle(c("detail.alert"), isOn: Binding(get: { current.notificationEnabled },
                                                                set: { on in Task { await detail.setAlert(on) } }))
                            .toggleStyle(.switch)
                            .padding(14)
                        RowDivider()
                        HStack {
                            Button(c("devices.rename")) {
                                newName = current.displayName
                                renaming = true
                            }
                            Spacer()
                            Button(role: .destructive) { confirmRemove = true } label: { Text(c("devices.remove")) }
                        }
                        .padding(14)
                    }
                }
                if let error = detail.actionError {
                    ErrorCard(title: error, message: nil, retryTitle: nil, helpTitle: c("common.getHelp"))
                }
            }
        }
        .sheet(isPresented: $renaming) {
            VStack(alignment: .leading, spacing: 12) {
                Text(c("devices.renameTitle")).font(.headline)
                TextField(c("devices.name"), text: $newName).textFieldStyle(.roundedBorder).frame(width: 300)
                HStack {
                    Spacer()
                    Button(c("common.cancel")) { renaming = false }.keyboardShortcut(.cancelAction)
                    Button(c("common.save")) {
                        renaming = false
                        Task { await detail?.rename(to: newName) }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
        .confirmationDialog(isThisMac ? c("devices.removeThisMacTitle", ["name": current.displayName]) : c("devices.removeTitle", ["name": current.displayName]),
                            isPresented: $confirmRemove) {
            Button(isThisMac ? c("devices.removeThisMacConfirm") : c("devices.removeConfirm"), role: .destructive) {
                Task {
                    if await detail?.remove() == true { model.selectedDeviceID = nil }
                }
            }
        } message: {
            Text(isThisMac ? c("devices.removeThisMacBody") : c("devices.removeBody"))
        }
    }
}
#endif

