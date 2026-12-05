import SwiftUI
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// EasyMesh (web: WuspEasyMeshTab.svelte) and a read-only WantasticMesh view
// (owner decision; web: WuspWantasticMeshTab.svelte, lib/wantasticMesh.ts).

public struct EasyMeshTab: View {
    let d: DeviceStrings
    let device: Peer
    let page: DevicePageModel
    @State private var probed = false
    @State private var confirm: ConfirmRequest?
    @State private var notice: (String, Tone)?
    @State private var parents: [String: String] = [:]

    public init(d: DeviceStrings, device: Peer, page: DevicePageModel) {
        self.d = d
        self.device = device
        self.page = page
    }

    private var editable: Bool { device.viewerCanWrite }

    public var body: some View {
        let mesh = page.data?.easyMesh ?? EasyMeshState()
        let current = mesh.parents()
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("EasyMesh").font(.title3.weight(.semibold))
                    Spacer()
                    if page.syncing { ProgressView().controlSize(.small); Text(d("p2.mesh.probing")).font(.caption).foregroundStyle(WTColor.textSecondary) }
                }
                let facts = [mesh.role.isEmpty ? nil : d("p2.mesh.role", ["role": mesh.role]),
                             mesh.packageVersion.isEmpty ? nil : mesh.packageVersion,
                             mesh.agentVersion.isEmpty ? nil : "MAP \(mesh.agentVersion)",
                             mesh.upstreamMac.isEmpty ? nil : d("p2.mesh.upstream", ["mac": mesh.upstreamMac])].compactMap { $0 }
                Text(facts.joined(separator: " · ")).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                if !mesh.lastStatus.isEmpty {
                    ActionNotice(text: [mesh.lastStatus, mesh.lastMessage].filter { !$0.isEmpty }.joined(separator: ": "),
                                 tone: mesh.lastStatus == "Success" ? .good : (mesh.lastStatus.lowercased().contains("fail") ? .bad : .info))
                }
            }
            .wtCard(radius: 16)
            if let notice { ActionNotice(text: notice.0, tone: notice.1) }
            if editable && mesh.writable {
                let actions = EasyMeshState.quickActions.filter(mesh.supports)
                if !actions.isEmpty || (mesh.canSetMode && !mesh.isController) {
                    MacSection(d("p2.mesh.actions")) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading, spacing: 8) {
                            ForEach(actions, id: \.self) { a in
                                Button(d.or("p2.mesh.act." + a, a)) {
                                    Task { await act(EasyMeshState.action(a), [], refresh: true) }
                                }
                            }
                            if mesh.canSetMode && !mesh.isController {
                                Button(d("p2.mesh.promote")) {
                                    confirm = ConfirmRequest(title: d("p2.mesh.promoteTitle"), message: d("p2.mesh.promoteBody"), action: d("p2.mesh.promote")) {
                                        let (c, i) = EasyMeshState.setMode("Controller")
                                        await act(c, i, refresh: true)
                                    }
                                }
                            }
                        }
                        .padding(14)
                    }
                }
            }
            MacSection(d("p2.mesh.nodes", ["n": "\(mesh.nodes.count)"])) {
                if mesh.nodes.isEmpty { Text(d("p2.none")).font(.subheadline).foregroundStyle(WTColor.textSecondary).padding(14) }
                ForEach(Array(mesh.nodes.enumerated()), id: \.element.id) { i, n in
                    if i > 0 { RowDivider() }
                    MacRow(n.name.isEmpty ? n.mac : n.name,
                           detail: [n.role, n.mac, n.address, d("p2.mesh.hops", ["n": "\(n.hops)"]), n.status].filter { !$0.isEmpty }.joined(separator: " · "),
                           symbol: n.hops == 0 ? "wifi.router.fill" : "wifi.router", tint: n.status.lowercased() == "online" || n.status.isEmpty ? .devices : .exitOff) {
                        if editable && mesh.canApplyTopology && !n.mac.isEmpty {
                            Picker(d("p2.mesh.parent"), selection: Binding(get: { parents[n.mac] ?? current[n.mac] ?? "" },
                                                                          set: { parents[n.mac] = $0 })) {
                                Text(d("p2.mesh.root")).tag("")
                                ForEach(mesh.nodes.filter { $0.mac != n.mac && !$0.mac.isEmpty }) { p in
                                    Text(p.name.isEmpty ? p.mac : p.name).tag(p.mac)
                                }
                            }
                            .frame(maxWidth: 200)
                        }
                    }
                }
                let changed = parents.filter { current[$0.key] ?? "" != $0.value }
                if editable && mesh.canApplyTopology && !changed.isEmpty {
                    let doc = mesh.topologyDocument(parents: changed)
                    HStack {
                        if doc == nil { Text(d("p2.mesh.invalid")).font(.caption).foregroundStyle(WTColor.danger) }
                        Spacer()
                        Button(d("p2.olt.ctl.discard")) { parents = [:] }
                        Button(d("p2.mesh.apply")) {
                            guard let doc else { return }
                            confirm = ConfirmRequest(title: d("p2.mesh.applyTitle"), message: d("p2.mesh.applyBody"), action: d("p2.mesh.apply"),
                                                     lines: changed.map { k, v in
                                                         let name = mesh.nodes.first { $0.mac == k }.map { $0.name.isEmpty ? k : $0.name } ?? k
                                                         let parent = mesh.nodes.first { $0.mac == v }.map { $0.name.isEmpty ? v : $0.name } ?? d("p2.mesh.root")
                                                         return "\(name) → \(parent)"
                                                     }) {
                                let (c, i) = EasyMeshState.applyTopology(doc)
                                let reply = await page.operate(c, inputs: i, key: "easymesh")
                                // The agent converges and reports itself; no polling here.
                                let msg = reply?.outputs.first { $0.path.hasSuffix(".LastOperationMessage") }?.value
                                notice = reply?.outcome.isFailure == true ? operateNotice(reply, page: page, d: d)
                                    : (msg?.isEmpty == false ? msg! : d("p2.mesh.applying"), .info)
                                parents = [:]
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(doc == nil)
                    }
                    .padding(14)
                }
            }
            if !mesh.links.isEmpty {
                MacSection(d("p2.mesh.links")) {
                    ForEach(mesh.links) { l in
                        ValueRow(label: "\(name(mesh, l.sourceMac, l.sourceNode)) → \(name(mesh, l.targetMac, l.targetNode))",
                                 value: [l.type, l.status, l.quality].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                }
            }
            if !mesh.clients.isEmpty {
                MacSection(d("p2.mesh.clients", ["n": "\(mesh.clients.count)"])) {
                    ForEach(mesh.clients) { c in
                        MacRow(c.mac, detail: [c.network, c.signal.isEmpty ? "" : c.signal + " dBm"].filter { !$0.isEmpty }.joined(separator: " · ")) {
                            if editable && mesh.canRemoveStation {
                                Button(d("p2.mesh.remove")) {
                                    confirm = ConfirmRequest(title: d("p2.mesh.removeTitle", ["mac": c.mac]), message: d("p2.mesh.removeBody"),
                                                             action: d("p2.mesh.remove")) {
                                        let (cmd, i) = EasyMeshState.removeStation(c.network, user: c.mac)
                                        await act(cmd, i, refresh: true)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .confirmSheet($confirm, d: d)
        // The web's control-channel probe: one live re-read when the tab
        // opens, so the operations see the agent's current state.
        .task(id: page.publicKey) {
            guard !probed else { return }
            probed = true
            await page.refresh()
        }
    }

    private func name(_ mesh: EasyMeshState, _ mac: String, _ path: String) -> String {
        if let n = mesh.nodes.first(where: { !mac.isEmpty && $0.mac == mac }) { return n.name.isEmpty ? n.mac : n.name }
        return mac.isEmpty ? path : mac
    }

    private func act(_ command: String, _ inputs: [WUSPParam], refresh: Bool) async {
        let reply = await page.operate(command, inputs: inputs, key: "easymesh")
        if EasyMeshState.confirmed(reply) {
            notice = (d("m.notice.done"), .good)
            if refresh { await page.refresh() }
        } else if reply?.outcome == .pending {
            notice = (d("m.notice.pending"), .info)
        } else {
            let msg = reply?.outputs.first { $0.path.hasSuffix(".LastOperationMessage") }?.value
            notice = msg?.isEmpty == false ? (msg!, .bad) : operateNotice(reply, page: page, d: d)
            if reply?.outcome.succeeded == true, msg?.isEmpty != false { notice = (d("p2.mesh.notConfirmed"), .bad) }
        }
    }
}

public struct WantasticMeshTab: View {
    let d: DeviceStrings
    let device: Peer
    let page: DevicePageModel

    public init(d: DeviceStrings, device: Peer, page: DevicePageModel) {
        self.d = d
        self.device = device
        self.page = page
    }

    public var body: some View {
        let mesh = page.data?.mesh ?? WMeshState()
        // The web calls the snapshot old past twice the re-sync threshold (4 min).
        let stale = page.state?.lastSyncAt.map { Date().timeIntervalSince($0) > 240 } ?? true
        let health = mesh.health(snapshotStale: stale)
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(d("p2.wmesh.title")).font(.title3.weight(.semibold))
                    Spacer()
                    ToneLabel(text: d("p2.wmesh.health." + health.state.rawValue, ["n": "\(health.count)"]), tone: health.tone)
                }
                Text(d("p2.wmesh.readOnly")).font(.caption).foregroundStyle(WTColor.textSecondary)
                let facts: [(String, String)] = [
                    (d("p2.wmesh.state"), d.or("p2.wmesh.state." + mesh.state, mesh.state)),
                    (d("p2.wmesh.role"), mesh.root ? d("p2.wmesh.root") : d("p2.wmesh.relay")),
                    (d("p2.wmesh.nodes"), "\(mesh.activeNodes)" + (mesh.staleNodes > 0 ? " · " + d("p2.wmesh.silent", ["n": "\(mesh.staleNodes)"]) : "")),
                    (d("p2.wmesh.backhaul"), "\(mesh.backhaulLinks)"),
                    (d("p2.wmesh.uptime"), mesh.uptimeS > 0 ? OLTOptics.uptime(mesh.uptimeS) : ""),
                    (d("p2.wmesh.controllerRtt"), mesh.controllerRttUs.map { WiFiStationMetrics.micros($0) } ?? ""),
                    (d("p2.wmesh.conflicts"), mesh.channelConflicts > 0 ? "\(mesh.channelConflicts)" : ""),
                ].filter { !$0.1.isEmpty }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ForEach(facts, id: \.0) { f in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.0).font(.caption).foregroundStyle(WTColor.textSecondary)
                            Text(f.1).font(.body.monospacedDigit())
                        }
                    }
                }
                if !mesh.stateDetail.isEmpty && !mesh.running {
                    Text(mesh.stateDetail).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                }
                if stale { Label(d("p2.wmesh.stale"), systemImage: "clock.badge.exclamationmark").font(.caption).foregroundStyle(.orange) }
            }
            .wtCard(radius: 16)
            let backhaul: [(String, String)] = [
                ("SSID", mesh.backhaulSSID), (d("p2.wmesh.iface"), mesh.backhaulIface),
                (d("p2.links.freq"), mesh.backhaulFrequencyMhz > 0 ? "\(Int(mesh.backhaulFrequencyMhz)) MHz" : ""),
                (d("p2.wmesh.path"), mesh.selectedPath.isEmpty ? "" : d.or("p2.wmesh.path." + mesh.selectedPath, mesh.selectedPath)),
                (d("p2.wmesh.link"), mesh.backhaulManaged ? (mesh.backhaulUp ? d("p2.up") : d("p2.down")) : ""),
                (d("p2.wmesh.network"), mesh.networkID), (d("p2.wmesh.controller"), mesh.controllerAddress),
            ].filter { !$0.1.isEmpty }
            if !backhaul.isEmpty {
                MacSection(d("p2.wmesh.backhaul")) { ForEach(backhaul, id: \.0) { ValueRow(label: $0.0, value: $0.1, mono: true) } }
            }
            ForEach(mesh.nodes) { n in
                MacSection(n.nodeID + (n.isSelf ? " · " + d("p2.wmesh.this") : "")) {
                    let status: Tone = n.stale ? .bad : (n.telemetryStale ? .warn : .good)
                    MacRow(n.stale ? d("p2.wmesh.nodeSilent") : d("p2.wmesh.nodeReporting"),
                           detail: [d("p2.wmesh.reportAge", ["s": "\(Int(n.reportAgeS))"]),
                                    n.rttUs.map { "RTT " + WiFiStationMetrics.micros($0) } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")) {
                        Image(systemName: ToneLabel.symbol(status)).foregroundStyle(ToneLabel.color(status))
                    }
                    ForEach(n.radios) { r in
                        ValueRow(label: [r.band, r.iface].filter { !$0.isEmpty }.joined(separator: " · "),
                                 value: [r.channel > 0 ? "ch \(r.channel)" : "", r.widthMhz > 0 ? "\(r.widthMhz) MHz" : "",
                                         r.utilization > 0 ? "\(Int(r.utilization))%" : "", r.backhaul ? d("p2.wmesh.backhaulRadio") : "",
                                         r.mlo ? "MLO" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                    ForEach(n.links) { l in
                        let tone: Tone = l.anomaly == true ? .bad : (l.degrading == true || l.signalDbm < -75 ? .warn : (l.counted ? .good : .muted))
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: ToneLabel.symbol(tone)).foregroundStyle(ToneLabel.color(tone)).font(.caption)
                            Text(l.peerMac).font(.callout.monospaced())
                            Spacer()
                            Text([fmt(l.signalDbm, "dBm"), l.txRateKbps.map { WiFiStationMetrics.kbps($0) } ?? "",
                                  l.bidirectional ? d("p2.wmesh.both") : d("p2.wmesh.oneWay"), l.backhaul ? d("p2.wmesh.backhaulRadio") : ""]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(WTColor.textSecondary)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 4)
                    }
                }
            }
        }
    }
}

/// Every client's last measurements (web: WuspWiFiStationDetail).
public struct StationMetricsSection: View {
    let stations: [WiFiStationMetrics]
    let d: DeviceStrings
    @State private var open: Int?

    public init(stations: [WiFiStationMetrics], d: DeviceStrings) {
        self.stations = stations
        self.d = d
    }

    public var body: some View {
        MacSection(d("p2.sta.title", ["n": "\(stations.count)"])) {
            ForEach(Array(stations.enumerated()), id: \.element.id) { i, s in
                if i > 0 { RowDivider() }
                VStack(alignment: .leading, spacing: 0) {
                    Button { open = open == s.id ? nil : s.id } label: {
                        HStack(spacing: 8) {
                            Image(systemName: open == s.id ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold))
                                .foregroundStyle(WTColor.textSecondary)
                            Text(s.mac.isEmpty ? "#\(s.id)" : s.mac).font(.body.monospaced())
                            if !s.ip.isEmpty { Text(s.ip).font(.caption.monospaced()).foregroundStyle(WTColor.textSecondary) }
                            Spacer()
                            if let sig = s.signal {
                                let tone = WirelessLink.signalTone(sig)
                                Text(fmt(sig, "dBm")).font(.callout.monospacedDigit()).foregroundStyle(ToneLabel.color(tone))
                            }
                            Text(WiFiStationMetrics.kbps(s.txRate)).font(.caption.monospacedDigit()).foregroundStyle(WTColor.textSecondary)
                        }
                        .contentShape(Rectangle())
                        .padding(.horizontal, 14).padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    if open == s.id { detail(s) }
                }
            }
        }
    }

    @ViewBuilder
    private func detail(_ s: WiFiStationMetrics) -> some View {
        let rows = detailRows(s)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows, id: \.0) { ValueRow(label: $0.0, value: $0.1) }
            if let h = s.history, h.samples.count > 1 {
                let snr = h.samples.compactMap { x -> HistoryPoint? in
                    guard let a = x.values[WiFiMetric.signal.rawValue], let b = x.values[WiFiMetric.noise.rawValue], a != 0, b != 0 else { return nil }
                    return HistoryPoint(time: x.time, value: a - b, series: "SNR")
                }
                let distance = h.series(.distance).map { HistoryPoint(time: $0.time, value: $0.value, series: d("p2.sta.distance")) }
                let retries = h.series(.txRetries).map { HistoryPoint(time: $0.time, value: $0.value, series: d("p2.sta.retries")) }
                let expected = h.series(.expectedThroughput).map { HistoryPoint(time: $0.time, value: $0.value, series: d("p2.sta.expected")) }
                VStack(alignment: .leading, spacing: 12) {
                    if snr.count > 1 { chart("SNR", snr) { "\(Int($0.rounded())) dB" } }
                    if expected.count > 1 { chart(d("p2.sta.expected"), expected) { WiFiStationMetrics.kbps($0) } }
                    if distance.count > 1 { chart(d("p2.sta.distance"), distance) { WirelessLinksRPC.distance($0) } }
                    if retries.count > 1 { chart(d("p2.sta.retries"), retries) { "\(Int($0))" } }
                }
                .padding(14)
            }
        }
        .padding(.leading, 18)
    }

    private func detailRows(_ s: WiFiStationMetrics) -> [(String, String)] {
        typealias M = WiFiStationMetrics
        var out: [(String, String)] = []
        func add(_ k: String, _ v: String?) { if let v, !v.isEmpty { out.append((k, v)) } }
        add("SNR", s.snr.map { fmt($0, "dB") })
        add(d("p2.sta.noise"), s.noise.map { fmt($0, "dBm") })
        add(d("p2.sta.phyTx"), s.txRate.map(M.kbps))
        add(d("p2.sta.phyRx"), s.rxRate.map(M.kbps))
        add(d("p2.sta.expected"), s.expectedThroughput.map(M.kbps))
        let down: String? = s.downlink.map { "↓ " + M.kbps($0) }
        let up: String? = s.uplink.map { "↑ " + M.kbps($0) }
        add(d("p2.sta.measured"), [down, up].compactMap { $0 }.joined(separator: " · "))
        add(d("p2.sta.connected"), s.connectedTime.map(M.duration))
        add(d("p2.sta.inactive"), s.inactiveTime.map { M.duration($0 / 1000) })
        add(d("p2.sta.retries"), s.retransmissions.map { String(Int($0)) })
        add(d("p2.sta.bytes"), bytes(s))
        let avg: String? = s.latencyAverage.map(M.micros)
        let max: String? = s.latencyMaximum.map { "max " + M.micros($0) }
        let jit: String? = s.latencyJitter.map { "± " + M.micros($0) }
        add(d("p2.sta.latency"), [avg, max, jit].compactMap { $0 }.joined(separator: " · "))
        add(d("p2.sta.loss"), s.loss.map { String(format: "%.1f %%", $0 * 100) })
        add(d("p2.sta.distance"), s.distance.map { WirelessLinksRPC.distance($0) })
        add(d("p2.sta.interface"), s.interface)
        add(d("p2.sta.source"), s.source)
        return out
    }

    private func bytes(_ s: WiFiStationMetrics) -> String {
        guard s.bytesSent != nil || s.bytesReceived != nil else { return "" }
        let f = { (v: Double?) -> String in v.map { ByteText.string(Int64($0)) } ?? "—" }
        return "↓ " + f(s.bytesSent) + " · ↑ " + f(s.bytesReceived)
    }

    private func chart(_ title: String, _ points: [HistoryPoint], format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold))
            HistoryChart(points: points, format: format).frame(height: 110)
        }
    }
}
