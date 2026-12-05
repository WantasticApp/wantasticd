// The device page's tabs on iPhone and iPad (MAC_MAIN_WINDOW.md section
// 5.2): each a pushed inset grouped list; the Mac's tables become two-line
// rows. Every tab reads the one parsed snapshot: opening a tab makes no call.
#if os(iOS)
import MapKit
import SwiftUI
import UIKit
import WantasticConsoleAPI
import WantasticDevicePages

/// One tab, pushed from the device page.
struct DeviceTabScreen: View {
    let tab: DeviceTab
    let ctx: DeviceContext
    let peerID: String
    let detail: DeviceDetailStore
    let page: DevicePageModel?
    let actions: DeviceActions
    let onRemoved: () -> Void

    var body: some View {
        let data = page?.data ?? DeviceData()
        let d = ctx.d
        Group {
            if let peer = detail.peer.value {
                switch tab {
                case .overview: OverviewTabIOS(ctx: ctx, peer: peer, data: data, stats: detail.stats.value, actions: actions)
                case .interfaces: InterfacesTabIOS(d: d, rows: data.interfaces)
                case .wifi:
                    WiFiTabIOS(d: d, wifi: data.wifi)
                        .toolbar {
                            if !data.wifiStations.isEmpty || !data.wifiHistory.isEmpty {
                                ToolbarItem(placement: .primaryAction) {
                                    NavigationLink {
                                        // The shared per-client metrics and history (DEVICE_PARITY.md).
                                        ScrollView {
                                            VStack(alignment: .leading, spacing: 20) {
                                                if !data.wifiStations.isEmpty { StationMetricsSection(stations: data.wifiStations, d: d) }
                                                if !data.wifiHistory.isEmpty { WiFiHistorySection(rows: data.wifiHistory, d: d) }
                                            }
                                            .padding()
                                        }
                                        .navigationTitle(d("p2.sta.screen"))
                                        .navigationBarTitleDisplayMode(.inline)
                                    } label: {
                                        Label(d("p2.sta.screen"), systemImage: "chart.xyaxis.line")
                                    }
                                }
                            }
                        }
                case .cellular:
                    CellularTabIOS(d: d, cellular: data.cellular)
                        .toolbar {
                            if let page {
                                ToolbarItem(placement: .primaryAction) {
                                    NavigationLink {
                                        // Tower card, maps, neighbours and signal history.
                                        ScrollView {
                                            VStack(alignment: .leading, spacing: 20) {
                                                if let fix = data.cellular.gnss {
                                                    GNSSMapCard(latitude: fix.latitude, longitude: fix.longitude, source: fix.source, d: d)
                                                }
                                                CellularHistorySection(device: peer, page: page, d: d)
                                            }
                                            .padding()
                                        }
                                        .navigationTitle(d("p2.tower.title"))
                                        .navigationBarTitleDisplayMode(.inline)
                                    } label: {
                                        Label(d("p2.tower.title"), systemImage: "antenna.radiowaves.left.and.right")
                                    }
                                }
                            }
                        }
                case .lan: LanTabIOS(d: d, rows: data.lan)
                case .users: UsersTabIOS(d: d, users: data.users)
                case .firewall: FirewallTabIOS(d: d, firewall: data.firewall)
                case .routes: RoutesTabIOS(d: d, rows: data.routes)
                case .dns: DNSTabIOS(d: d, dns: data.dns)
                case .information: InformationTabIOS(ctx: ctx, detail: detail, onRemoved: onRemoved)
                case .tools: DeviceToolsTabScreen(ctx: ctx, peer: peer, page: page, actions: actions)
                // The management tabs: the same shared pages as the Mac,
                // in a scrolling iOS layout.
                case .settings, .dataModel, .backups, .routeros, .fiber, .links, .easyMesh, .wantasticMesh:
                    if let page {
                        ScrollView {
                            ManagementTabContent(tab: tab, d: d, device: peer, page: page)
                                .padding()
                        }
                        .refreshable {
                            // Snapshot tabs re-sync the device; the RouterOS,
                            // links and backups pages re-read their own data.
                            switch tab {
                            case .routeros, .links, .backups:
                                NotificationCenter.default.post(name: Notification.Name("app.wantastic.refresh"), object: nil)
                            default:
                                await page.refresh()
                            }
                        }
                    } else {
                        ProgressView()
                    }
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(d.tabTitle(tab))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// "This device doesn't report this information."
struct NoDataIOS: View {
    let d: DeviceStrings
    var body: some View {
        ContentUnavailableView(d("state.noData"), systemImage: "tray")
    }
}

/// A label and a value; monospaced, copyable values for addresses and keys.
struct DeviceValueRow: View {
    let label: String
    let value: String?
    var mono = false
    var copyable = false
    var d: DeviceStrings

    var body: some View {
        let shown = value.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
        LabeledContent(label) {
            Text(mono ? d.ltr(shown) : shown)
                .font(mono ? .body.monospaced() : .body)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .contextMenu {
            if copyable, let value, !value.isEmpty {
                Button(d("common.copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = value }
            }
        }
    }
}

/// Two lines: a title and a detail (the Mac's table rows on a phone).
struct TwoLineRow<Trailing: View>: View {
    let title: String
    let detail: String
    var symbol: String?
    var tint: WTTint = .devices
    var monoTitle = false
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: WTSpace.m) {
            if let symbol { WTIconCircle(symbol, tint: tint) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(monoTitle ? WTType.rowTitle.monospaced() : WTType.rowTitle).lineLimit(1)
                    .truncationMode(.middle)
                if !detail.isEmpty {
                    Text(detail).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary).lineLimit(3)
                }
            }
            Spacer(minLength: WTSpace.s)
            trailing()
        }
        .accessibilityElement(children: .combine)
    }
}

extension TwoLineRow where Trailing == EmptyView {
    init(title: String, detail: String, symbol: String? = nil, tint: WTTint = .devices, monoTitle: Bool = false) {
        self.init(title: title, detail: detail, symbol: symbol, tint: tint, monoTitle: monoTitle) { EmptyView() }
    }
}

/// A usage bar row: CPU, memory, a volume.
struct UsageRow: View {
    let label: String
    let fraction: Double
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: WTSpace.xs) {
            HStack {
                Text(label)
                Spacer()
                Text(text).monospacedDigit().foregroundStyle(WTColor.textSecondary)
            }
            ProgressView(value: min(1, max(0, fraction)))
                .tint(fraction > 0.9 ? WTColor.danger : (fraction > 0.75 ? WTTint.heroWarn.text : WTTint.direct.text))
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Overview

struct OverviewTabIOS: View {
    let ctx: DeviceContext
    let peer: Peer
    let data: DeviceData
    let stats: PeerStats?
    let actions: DeviceActions

    var body: some View {
        let d = ctx.d
        let sys = data.system
        let tunnel = ctx.host.tunnelPeer(publicKey: peer.publicKey)
        List {
            Section {
                Grid(horizontalSpacing: WTSpace.m, verticalSpacing: WTSpace.m) {
                    GridRow {
                        WTSummaryTile(symbol: peer.isOnline ? "checkmark.circle" : "moon.zzz",
                                      value: peer.isOnline ? d("header.online") : d("header.offline"),
                                      label: d("ov.status"), caption: peer.isOnline ? tunnel?.path : d.relative(peer.lastSeen),
                                      tint: peer.isOnline ? .direct : .exitOff)
                        WTSummaryTile(symbol: "clock", value: d.duration(seconds: sys.uptimeSeconds), label: d("ov.uptime"),
                                      tint: .relay)
                    }
                    GridRow {
                        WTSummaryTile(symbol: "arrow.up.arrow.down",
                                      value: d.bytes(stats.map { $0.rxBytes + $0.txBytes } ?? (peer.rxBytes + peer.txBytes)),
                                      label: d("ov.traffic"),
                                      caption: "↓ \(d.bytes(stats?.rxBytes ?? peer.rxBytes)) ↑ \(d.bytes(stats?.txBytes ?? peer.txBytes))",
                                      tint: .exit)
                        WTSummaryTile(symbol: "cpu", value: d.percent(sys.cpuPercent), label: d("ov.cpu"),
                                      caption: sys.memoryUsedFraction.map { "\(d("ov.memory")) \(d.percent($0 * 100))" },
                                      tint: .devices)
                    }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            .listRowSeparator(.hidden)

            if sys.cpuPercent != nil || sys.memoryUsedFraction != nil || !sys.volumes.isEmpty {
                Section(d("ov.health")) {
                    if let cpu = sys.cpuPercent { UsageRow(label: d("ov.cpu"), fraction: cpu / 100, text: d.percent(cpu)) }
                    if let mem = sys.memoryUsedFraction { UsageRow(label: d("ov.memory"), fraction: mem, text: d.percent(mem * 100)) }
                    ForEach(sys.volumes) { v in
                        UsageRow(label: "\(d("ov.storage")) \(v.mountPoint)", fraction: v.fraction, text: d.percent(v.fraction * 100))
                    }
                }
            }
            if let speed = sys.speedTest {
                Section {
                    HStack(spacing: WTSpace.s) {
                        WTMiniTile(value: d.bitrate(speed.downloadBps), label: d("ov.download"))
                        WTMiniTile(value: d.bitrate(speed.uploadBps), label: d("ov.upload"))
                        WTMiniTile(value: d.ms(speed.latencyMs), label: d("ov.latency"))
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                } header: {
                    Text(d("ov.speedTest"))
                } footer: {
                    Text([d("ov.speedTestNote"), speed.observedAt.map { d.relative($0) }].compactMap { $0 }.joined(separator: " "))
                }
            }
            Section(d("ov.identity")) {
                DeviceValueRow(label: d("ov.manufacturer"), value: sys.manufacturer, d: d)
                DeviceValueRow(label: d("ov.model"), value: sys.model ?? peer.fingerprint?.model, d: d)
                DeviceValueRow(label: d("ov.software"), value: sys.softwareVersion ?? peer.fingerprint?.summary, d: d)
                if sys.hardwareVersion != nil { DeviceValueRow(label: d("ov.hardware"), value: sys.hardwareVersion, d: d) }
                if sys.serialNumber != nil {
                    DeviceValueRow(label: d("ov.serial"), value: sys.serialNumber, mono: true, copyable: true, d: d)
                }
            }
            Section(d("ov.addresses")) {
                DeviceValueRow(label: d("ov.vpnIP"), value: peer.assignedIp, mono: true, copyable: true, d: d)
                DeviceValueRow(label: d("ov.publicIP"), value: peer.endpoint, mono: true, copyable: true, d: d)
                if sys.hostname != nil { DeviceValueRow(label: d("ov.hostname"), value: sys.hostname, d: d) }
                ForEach(data.interfaces.filter { !$0.ipv4.isEmpty && $0.name != "lo" }.prefix(4)) { i in
                    DeviceValueRow(label: i.name, value: i.ipv4.joined(separator: ", "), mono: true, copyable: true, d: d)
                }
            }
            if let loc = sys.location ?? data.cellular.gnss {
                Section(d("ov.location")) {
                    let coord = CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)
                    Map(initialPosition: .region(MKCoordinateRegion(center: coord, latitudinalMeters: 4000,
                                                                    longitudinalMeters: 4000))) {
                        Marker(peer.displayName, coordinate: coord)
                    }
                    .frame(height: 180)
                    .listRowInsets(EdgeInsets())
                    Button(d("ov.openMap")) {
                        let item = MKMapItem(placemark: MKPlacemark(coordinate: coord))
                        item.name = peer.displayName
                        item.openInMaps()
                    }
                }
            }
            RemoteAccessSections(ctx: ctx, peer: peer, report: data.remote, actions: actions,
                                 screen: "overview")
        }
        .listStyle(.insetGrouped)
        .denseList()
        .deviceActions(actions, ctx: ctx, screen: "overview")
    }
}

// MARK: - Interfaces

struct InterfacesTabIOS: View {
    let d: DeviceStrings
    let rows: [DeviceInterface]

    var body: some View {
        if rows.isEmpty {
            NoDataIOS(d: d)
        } else {
            List {
                ForEach(rows) { r in
                    Section {
                        HStack {
                            Label {
                                Text(r.name).font(.headline)
                            } icon: {
                                Image(systemName: r.isUp == false ? "circle" : "circle.fill")
                                    .foregroundStyle(r.isUp == false ? WTColor.textSecondary : WTTint.direct.text)
                                    .imageScale(.small)
                            }
                            Spacer()
                            WTStatusCapsule(r.status ?? (r.enabled == true ? d("common.on") : "—"),
                                            tint: r.isUp == false ? .exitOff : .direct)
                        }
                        .accessibilityElement(children: .combine)
                        if !r.ipv4.isEmpty { DeviceValueRow(label: d("if.ipv4"), value: r.ipv4.joined(separator: ", "), mono: true, copyable: true, d: d) }
                        if !r.ipv6.isEmpty { DeviceValueRow(label: d("if.ipv6"), value: r.ipv6.joined(separator: ", "), mono: true, copyable: true, d: d) }
                        if r.mac != nil { DeviceValueRow(label: d("if.mac"), value: r.mac, mono: true, copyable: true, d: d) }
                        if let speed = r.speedMbps { DeviceValueRow(label: d("if.speed"), value: d.ltr("\(speed) Mbit/s"), d: d) }
                        if r.rxBytes != nil || r.txBytes != nil {
                            DeviceValueRow(label: d("if.traffic"), value: "\(d.bytes(r.rxBytes)) / \(d.bytes(r.txBytes))", d: d)
                        }
                        if r.rxRate != nil {
                            DeviceValueRow(label: d("if.rate"), value: "↓ \(d.bitrate(r.rxRate)) ↑ \(d.bitrate(r.txRate))", d: d)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
        }
    }
}

// MARK: - Wi-Fi

struct WiFiTabIOS: View {
    let d: DeviceStrings
    let wifi: WiFiState

    var body: some View {
        if wifi.isEmpty {
            NoDataIOS(d: d)
        } else {
            List {
                if !wifi.radios.isEmpty {
                    Section(d("wifi.radios")) {
                        ForEach(wifi.radios) { r in
                            NavigationLink {
                                radioDetail(r)
                            } label: {
                                TwoLineRow(title: r.band ?? r.name,
                                           detail: [r.name, r.channel.map { "\(d("wifi.channel")) \($0)" }, r.bandwidth,
                                                    r.stations.map { "\(d("wifi.stationCount")) \($0)" }]
                                            .compactMap { $0 }.joined(separator: " · "),
                                           symbol: "antenna.radiowaves.left.and.right",
                                           tint: r.enabled == false ? .exitOff : .relay) {
                                    WTStatusCapsule(r.status ?? "—", tint: (r.status ?? "").lowercased() == "up" ? .direct : .exitOff)
                                }
                            }
                        }
                    }
                }
                if !wifi.ssids.isEmpty {
                    Section(d("wifi.ssids")) {
                        ForEach(wifi.ssids) { s in
                            TwoLineRow(title: s.ssid,
                                       detail: [s.radio, s.bssid.map { d.ltr($0) }, s.hidden == true ? d("wifi.hidden") : nil]
                                        .compactMap { $0 }.joined(separator: " · "),
                                       symbol: "wifi", tint: s.enabled == false ? .exitOff : .exit) {
                                Text(s.status ?? (s.enabled == false ? d("common.off") : d("common.on")))
                                    .font(.footnote).foregroundStyle(WTColor.textSecondary)
                            }
                        }
                    }
                }
                Section(d("wifi.stations")) {
                    if wifi.stations.isEmpty {
                        Text(d("wifi.noStations")).foregroundStyle(WTColor.textSecondary)
                    }
                    ForEach(wifi.stations) { s in
                        TwoLineRow(title: d.ltr(s.mac),
                                   detail: [s.ssid, s.downRateKbps.map { d.bitrate(Double($0) * 1000) }, s.standard.map { "802.11\($0)" },
                                            "\(d.bytes(s.rxBytes)) / \(d.bytes(s.txBytes))"]
                                    .compactMap { $0 }.joined(separator: " · "),
                                   monoTitle: true) {
                            VStack(alignment: .trailing, spacing: 2) {
                                SignalBarsIOS(bars: s.bars)
                                Text(s.signal.map { d.ltr("\($0) dBm") } ?? "—").font(.caption).monospacedDigit()
                                    .foregroundStyle(WTColor.textSecondary)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
        }
    }

    private func radioDetail(_ r: WiFiRadio) -> some View {
        List {
            Section {
                DeviceValueRow(label: d("wifi.band"), value: r.band, d: d)
                DeviceValueRow(label: d("wifi.channel"),
                               value: r.channel.map { "\($0)" + (r.autoChannel == true ? " (\(d("common.auto")))" : "") }, d: d)
                DeviceValueRow(label: d("wifi.width"), value: r.bandwidth, d: d)
                DeviceValueRow(label: d("wifi.standard"), value: r.standards, d: d)
                DeviceValueRow(label: d("wifi.power"), value: r.txPower, d: d)
                DeviceValueRow(label: d("wifi.noise"), value: r.noise.map { d.ltr("\($0) dBm") }, d: d)
                DeviceValueRow(label: d("wifi.utilisation"), value: r.utilisation.map { d.percent($0) }, d: d)
                DeviceValueRow(label: d("wifi.stationCount"), value: r.stations.map { "\($0)" }, d: d)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(r.band ?? r.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Four signal bars (a symbol per bar count, plus the value as text).
struct SignalBarsIOS: View {
    let bars: Int?

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i < (bars ?? 0) ? WTTint.direct.text : WTColor.textSecondary.opacity(0.3))
                    .frame(width: 4, height: CGFloat(5 + i * 3))
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Cellular

struct CellularTabIOS: View {
    let d: DeviceStrings
    let cellular: CellularState

    var body: some View {
        if cellular.isEmpty {
            NoDataIOS(d: d)
        } else {
            List {
                ForEach(cellular.modems) { m in
                    Section {
                        Grid(horizontalSpacing: WTSpace.m, verticalSpacing: WTSpace.m) {
                            GridRow {
                                WTSummaryTile(symbol: "antenna.radiowaves.left.and.right", value: m.technology ?? "—",
                                              label: d("cell.technology"), caption: m.networkOperator, tint: .exit)
                                WTSummaryTile(symbol: "cellularbars", value: m.rsrp.map { d.ltr(String(format: "%.0f dBm", $0)) } ?? "—",
                                              label: "RSRP",
                                              caption: m.bars.map { String(repeating: "▮", count: $0) + String(repeating: "▯", count: 4 - $0) },
                                              tint: .relay)
                            }
                            GridRow {
                                WTSummaryTile(symbol: "waveform", value: m.sinr.map { d.ltr(String(format: "%.1f dB", $0)) } ?? "—",
                                              label: "SINR", caption: m.rsrq.map { d.ltr(String(format: "RSRQ %.1f dB", $0)) },
                                              tint: .direct)
                                WTSummaryTile(symbol: "dot.radiowaves.up.forward", value: m.band ?? "—", label: d("cell.band"),
                                              caption: m.cellID.map { "\(d("cell.cell")) \($0)" }, tint: .devices)
                            }
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                    .listRowSeparator(.hidden)
                    Section(m.name) {
                        DeviceValueRow(label: d("cell.modem"), value: [m.manufacturer, m.model].compactMap { $0 }.joined(separator: " "), d: d)
                        DeviceValueRow(label: d("if.status"), value: m.status, d: d)
                        DeviceValueRow(label: d("cell.apn"), value: m.apn, mono: true, d: d)
                        DeviceValueRow(label: d("if.ipv4"), value: m.ipv4, mono: true, copyable: true, d: d)
                        DeviceValueRow(label: d("cell.imei"), value: m.imei, mono: true, copyable: true, d: d)
                        DeviceValueRow(label: d("cell.temperature"), value: m.temperatureC.map { d.ltr(String(format: "%.0f °C", $0)) }, d: d)
                        DeviceValueRow(label: d("ov.traffic"), value: "↓ \(d.bytes(m.rxBytes))  ↑ \(d.bytes(m.txBytes))", d: d)
                    }
                    if !m.carriers.isEmpty {
                        Section(d("cell.carriers")) {
                            ForEach(m.carriers) { c in
                                TwoLineRow(title: [c.role, c.rat, c.band].compactMap { $0 }.joined(separator: " · "),
                                           detail: [c.pci.map { "PCI \($0)" }, c.rsrp.map { String(format: "RSRP %.0f", $0) },
                                                    c.rsrq.map { String(format: "RSRQ %.1f", $0) },
                                                    c.sinr.map { String(format: "SINR %.1f", $0) }]
                                            .compactMap { $0 }.map { d.ltr($0) }.joined(separator: " · "),
                                           symbol: "dot.radiowaves.left.and.right", tint: .relay)
                            }
                        }
                    }
                }
                if let loc = cellular.gnss {
                    Section(d("cell.location")) {
                        DeviceValueRow(label: d("ov.location"), value: String(format: "%.5f, %.5f", loc.latitude, loc.longitude),
                                       mono: true, copyable: true, d: d)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
        }
    }
}

// MARK: - LAN, Users, Firewall, Routes, DNS & DHCP (read only)

struct LanTabIOS: View {
    let d: DeviceStrings
    let rows: [LanNeighbor]

    var body: some View {
        if rows.isEmpty {
            NoDataIOS(d: d)
        } else {
            List {
                Section(d("lan.title")) {
                    ForEach(rows) { r in
                        TwoLineRow(title: r.hostname ?? r.ipv4 ?? r.ipv6 ?? "—",
                                   detail: [r.hostname != nil ? (r.ipv4 ?? r.ipv6).map { d.ltr($0) } : nil, r.mac.map { d.ltr($0) },
                                            r.vendor, r.interface,
                                            r.reachable == true ? d("lan.reachable") : r.lastSeen.map { d.relative($0) }]
                                    .compactMap { $0 }.joined(separator: " · "),
                                   symbol: r.isGateway ? "arrow.triangle.branch" : "desktopcomputer",
                                   tint: r.reachable == true ? .direct : .exitOff) {
                            if r.isGateway {
                                Text(d("lan.gateway")).font(.caption).foregroundStyle(WTColor.textSecondary)
                            }
                        }
                        .contextMenu {
                            if let ip = r.ipv4 ?? r.ipv6 {
                                Button(d("common.copyAddress"), systemImage: "doc.on.doc") { UIPasteboard.general.string = ip }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
        }
    }
}

struct UsersTabIOS: View {
    let d: DeviceStrings
    let users: OSUsersState

    var body: some View {
        if !users.isPresent {
            NoDataIOS(d: d)
        } else {
            List {
                Section {
                    ForEach(users.accounts.filter { !$0.hidden }) { a in
                        TwoLineRow(title: a.fullName ?? a.name,
                                   detail: [a.fullName != nil ? a.name : nil, a.administrator ? d("users.admin") : d("users.standard"),
                                            a.lastLogon.map { "\(d("users.lastLogon")) \(d.relative($0))" }]
                                    .compactMap { $0 }.joined(separator: " · "),
                                   symbol: a.administrator ? "person.badge.key.fill" : "person.fill",
                                   tint: a.enabled ? (a.administrator ? .exit : .devices) : .exitOff) {
                            if !a.enabled { WTStatusCapsule(d("users.disabled"), tint: .exitOff) }
                            if a.loggedIn { WTStatusCapsule(d("users.loggedIn"), tint: .direct) }
                        }
                    }
                } header: {
                    Text(d("users.accounts"))
                } footer: {
                    Text(d("users.viewOnly"))
                }
                if !users.sessions.isEmpty {
                    Section(d("users.sessions")) {
                        ForEach(users.sessions) { s in
                            TwoLineRow(title: s.account,
                                       detail: [s.type, s.client.map { d.ltr($0) }, s.loginTime.map { "\(d("users.since")) \(d.relative($0))" }]
                                        .compactMap { $0 }.joined(separator: " · "),
                                       symbol: "person.crop.rectangle", tint: .relay)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
        }
    }
}

struct FirewallTabIOS: View {
    let d: DeviceStrings
    let firewall: FirewallState

    var body: some View {
        if !firewall.isPresent {
            NoDataIOS(d: d)
        } else {
            List {
                Section {
                    row(d("fw.firewall"), onOff(firewall.enabled), "flame", firewall.enabled == true ? .direct : .exitOff)
                    row(d("fw.type"), firewall.type ?? "—", "list.bullet", .devices)
                    row(d("fw.config"), firewall.config ?? "—", "slider.horizontal.3", .devices)
                    row(d("fw.nat"), onOff(firewall.natEnabled), "arrow.left.arrow.right", .relay)
                    row(d("fw.portMappings"), "\(firewall.portMappings)", "arrow.turn.down.right", .exit)
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
        }
    }

    private func row(_ title: String, _ value: String, _ symbol: String, _ tint: WTTint) -> some View {
        WTIconRow(title, symbol: symbol, tint: tint) {
            Text(value).foregroundStyle(WTColor.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func onOff(_ value: Bool?) -> String {
        guard let value else { return "—" }
        return value ? d("common.on") : d("common.off")
    }
}

struct RoutesTabIOS: View {
    let d: DeviceStrings
    let rows: [RouteRow]

    var body: some View {
        if rows.isEmpty {
            NoDataIOS(d: d)
        } else {
            List {
                Section {
                    ForEach(rows) { r in
                        TwoLineRow(title: d.ltr(r.destination),
                                   detail: [r.gateway.map { "\(d("rt.gateway")) \(d.ltr($0))" }, r.interface,
                                            r.metric.map { "\(d("rt.metric")) \($0)" }, r.origin]
                                    .compactMap { $0 }.joined(separator: " · "),
                                   symbol: "arrow.triangle.branch", tint: r.enabled == false ? .exitOff : .relay,
                                   monoTitle: true)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
        }
    }
}

struct DNSTabIOS: View {
    let d: DeviceStrings
    let dns: DNSState

    var body: some View {
        if !dns.isPresent {
            NoDataIOS(d: d)
        } else {
            List {
                if !dns.servers.isEmpty {
                    Section(d("dns.servers")) {
                        ForEach(Array(dns.servers.enumerated()), id: \.offset) { i, s in
                            DeviceValueRow(label: "\(i + 1)", value: s, mono: true, copyable: true, d: d)
                        }
                    }
                }
                if !dns.leases.isEmpty {
                    Section(d("dns.leases")) {
                        ForEach(dns.leases) { l in
                            TwoLineRow(title: l.hostname ?? d.ltr(l.ip),
                                       detail: [l.hostname != nil ? d.ltr(l.ip) : nil, l.mac.map { d.ltr($0) }]
                                        .compactMap { $0 }.joined(separator: " · "),
                                       symbol: "network", tint: .direct)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
        }
    }
}

// MARK: - Information (the device detail that was here before)

struct InformationTabIOS: View {
    let ctx: DeviceContext
    let detail: DeviceDetailStore
    let onRemoved: () -> Void
    @State private var renaming = false
    @State private var newName = ""
    @State private var removing = false
    @Environment(\.consoleStrings) private var s

    var body: some View {
        let session = ctx.session
        if let peer = detail.peer.value {
            Form {
                Section {
                    StaleBanner(data: detail.peer)
                    copyable(s("detail.vpnIP"), peer.assignedIp)
                    if !peer.allowedIps.isEmpty { copyable(s("detail.addresses"), peer.allowedIps.joined(separator: ", ")) }
                    if !peer.endpoint.isEmpty { copyable(s("detail.endpoint"), peer.endpoint) }
                    if !peer.endpointCountryName.isEmpty || !peer.endpointCountryCode.isEmpty {
                        LabeledContent(s("detail.country"),
                                       value: peer.endpointCountryName.isEmpty ? peer.endpointCountryCode : peer.endpointCountryName)
                    }
                    if !peer.clientType.isEmpty { LabeledContent(s("detail.client"), value: peer.clientType) }
                    if let os = peer.fingerprint?.summary, !os.isEmpty { LabeledContent(s("detail.os"), value: os) }
                    if let created = peer.createdAt { LabeledContent(s("detail.added"), value: s.date(created)) }
                    if !peer.isOnline, let seen = peer.lastSeen { LabeledContent(s("detail.lastSeen"), value: s.date(seen)) }
                    LabeledContent(s("detail.traffic"), value: s("overview.trafficValue", [
                        "rx": s.bytes(detail.stats.value?.rxBytes ?? peer.rxBytes),
                        "tx": s.bytes(detail.stats.value?.txBytes ?? peer.txBytes),
                    ]))
                    if !peer.tags.isEmpty { LabeledContent(s("devices.col.tags"), value: peer.tags.joined(separator: ", ")) }
                    copyable(s("detail.publicKey"), peer.publicKey)
                } header: {
                    Text(s("detail.info"))
                }

                Section {
                    Toggle(s("detail.alert"), isOn: Binding(get: { peer.notificationEnabled },
                                                            set: { on in Task { await detail.setAlert(on) } }))
                        .needsConnection(session)
                }

                Section(s("detail.notes")) {
                    if detail.editingNotes {
                        TextEditor(text: Binding(get: { detail.notesDraft }, set: { detail.notesDraft = $0 }))
                            .frame(minHeight: 100)
                            .accessibilityLabel(s("detail.notes"))
                        HStack {
                            Button(s("common.cancel")) {
                                detail.notesDraft = peer.notes
                                detail.editingNotes = false
                            }
                            Spacer()
                            Button(s("common.save")) { Task { await detail.saveNotes() } }
                                .disabled(detail.savingNotes)
                        }
                        .buttonStyle(.borderless)
                    } else {
                        Text(peer.notes.isEmpty ? s("detail.notesEmpty") : peer.notes)
                            .foregroundStyle(peer.notes.isEmpty ? .secondary : .primary)
                        Button(s("common.edit")) { detail.editingNotes = true }
                            .needsConnection(session)
                    }
                }

                Section {
                    browserLink(s("detail.wusp"), "wusp", peer.id)
                    browserLink(s("detail.backups"), "backups", peer.id)
                } header: {
                    Text(s("detail.more"))
                }

                if !peer.isShared || peer.viewerCanWrite {
                    Section {
                        Button(s("devices.rename")) {
                            newName = peer.name
                            renaming = true
                        }
                        .needsConnection(session)
                        Button(RemoveTextIOS.confirm(s, thisDevice: detail.isThisMac), role: .destructive) { removing = true }
                            .needsConnection(session)
                            .accessibilityIdentifier("deviceRemove")
                    }
                }
            }
            .denseList()
            .alert(s("devices.renameTitle"), isPresented: $renaming) {
                TextField(s("devices.name"), text: $newName)
                Button(s("common.cancel"), role: .cancel) {}
                Button(s("common.save")) { Task { await detail.rename(to: newName) } }
            }
            .confirmationDialog(RemoveTextIOS.title(s, peer, thisDevice: detail.isThisMac), isPresented: $removing,
                                titleVisibility: .visible) {
                Button(RemoveTextIOS.confirm(s, thisDevice: detail.isThisMac), role: .destructive) {
                    Task { if await detail.remove() { onRemoved() } }
                }
                Button(s("common.cancel"), role: .cancel) {}
            } message: {
                Text(RemoveTextIOS.body(s, thisDevice: detail.isThisMac))
            }
        }
    }

    private func copyable(_ title: String, _ value: String) -> some View {
        let shown = s.ltr(value)
        return LabeledContent(title) {
            Text(shown)
                .font(.body.monospaced())
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .contextMenu {
            Button(s("common.copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = value }
        }
    }

    private func browserLink(_ title: String, _ section: String, _ id: String) -> some View {
        Button {
            ctx.session.open(.device(id: id, section: section))
        } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "arrow.up.forward.app")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(s("nav.opensInBrowser"))
            }
        }
    }
}

/// The shared management pages, by tab (iOS pushes each one).
struct ManagementTabContent: View {
    let tab: DeviceTab
    let d: DeviceStrings
    let device: Peer
    let page: DevicePageModel

    var body: some View {
        switch tab {
        case .settings: DeviceSettingsTab(d: d, device: device, page: page)
        case .dataModel: DataModelTab(d: d, page: page)
        case .backups: BackupsTab(d: d, device: device, page: page)
        case .routeros: RouterOSTab(d: d, device: device, page: page)
        case .fiber: FiberTab(d: d, device: device, page: page)
        case .links: LinksTab(d: d, device: device, page: page)
        case .easyMesh: EasyMeshTab(d: d, device: device, page: page)
        case .wantasticMesh: WantasticMeshTab(d: d, device: device, page: page)
        default: EmptyView()
        }
    }
}
#endif
