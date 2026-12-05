import Charts
import SwiftUI
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// Wireless links (web: LinksSection / LinkCard / LinkAntennaForm /
// LinkHistory). One GetTenantLinks when the tab opens and on Refresh; the
// tenant's antenna inputs are saved with SetTenantLinkAntenna.

public struct LinksTab: View {
    let d: DeviceStrings
    let device: Peer
    let page: DevicePageModel
    @State private var links: [WirelessLink]?
    @State private var error: String?
    @State private var loading = false
    @State private var editing: AntennaTarget?

    struct AntennaTarget: Identifiable {
        var id: String { end.peerID }
        let end: LinkEnd
    }

    public init(d: DeviceStrings, device: Peer, page: DevicePageModel) {
        self.d = d
        self.device = device
        self.page = page
    }

    private var peerID: String { device.publicKey.isEmpty ? device.id : device.publicKey }

    public var body: some View {
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            HStack {
                Text(d("p2.links.intro")).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button { Task { await load() } } label: { Label(d("header.refresh"), systemImage: "arrow.clockwise") }
                    .disabled(loading)
            }
            if let error {
                ErrorCard(title: d("p2.links.error"), message: error, retryTitle: d("p2.tryAgain"), helpTitle: d("common.getHelp")) {
                    Task { await load() }
                }
            }
            if let links {
                if links.isEmpty {
                    ContentUnavailableView(d("p2.links.none"), systemImage: "antenna.radiowaves.left.and.right.slash",
                                           description: Text(d("p2.links.noneHint")))
                }
                ForEach(links) { l in LinkCardView(link: l, d: d, canEdit: device.viewerCanWrite) { editing = AntennaTarget(end: $0) } }
            } else if error == nil {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .task(id: peerID) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticRefresh)) { _ in Task { await load() } }
        .sheet(item: $editing) { t in
            AntennaForm(end: t.end, d: d, api: page.deviceAPI) { saved in
                editing = nil
                if saved { Task { await load() } }
            }
        }
    }

    private func load() async {
        guard !loading, !peerID.isEmpty else { return }
        loading = true
        defer { loading = false }
        do {
            links = try await page.deviceAPI.wirelessLinks(peerID: peerID)
            error = nil
        } catch {
            self.error = writeErrorText(DevicePageModelMessage.text(error), d)
        }
    }
}

struct LinkCardView: View {
    let link: WirelessLink
    let d: DeviceStrings
    let canEdit: Bool
    let editAntenna: (LinkEnd) -> Void

    var body: some View {
        MacSection(link.ssid.isEmpty ? "\(link.local.title) ↔ \(link.remote.title)" : link.ssid, accessory: {
            ToneLabel(text: d.or("p2.links.conf." + link.confidence, link.confidence), tone: link.confidence == "confirmed" ? .good : (link.confidence == "one_sided" ? .muted : .info))
        }) {
            HStack(alignment: .top, spacing: 16) {
                endColumn(link.local, title: d("p2.links.thisEnd"))
                Divider()
                endColumn(link.remote, title: d("p2.links.farEnd"))
            }
            .padding(14)
            RowDivider()
            let facts: [(String, String)] = [
                (d("p2.links.freq"), link.frequencyMhz > 0 ? "\(Int(link.frequencyMhz)) MHz" + (link.widthMhz > 0 ? " · \(Int(link.widthMhz)) MHz" : "") : ""),
                (d("p2.links.distance"), WirelessLinksRPC.distance(link.distanceM)),
                (d("p2.links.toFar"), dir(link.toRemote)), (d("p2.links.toHere"), dir(link.toLocal)),
                (d("p2.links.latency"), link.latencyAvgUs.map { WiFiStationMetrics.micros($0) + (link.latencyLossPermille.map { $0 > 0 ? " · " + d("p2.links.loss", ["p": String(format: "%.1f", $0 / 10)]) : "" } ?? "") } ?? ""),
                (d("p2.links.predicted"), link.predictedRxDbm.map { fmt($0, "dBm") } ?? ""),
                (d("p2.links.fade"), link.fadeMarginDb.map { fmt($0, "dB") } ?? ""),
                (d("p2.links.fresnel"), link.fresnelClearanceM.map { fmt($0, "m", digits: 1) } ?? ""),
            ].filter { !$0.1.isEmpty && $0.1 != "—" }
            ForEach(facts, id: \.0) { ValueRow(label: $0.0, value: $0.1) }
            if let h = link.history, h.samples.count > 1 { LinkHistoryChart(history: h, d: d).padding(14) }
            if canEdit {
                HStack {
                    ForEach([link.local, link.remote].filter { !$0.peerID.isEmpty && $0.managed }, id: \.peerID) { end in
                        Button { editAntenna(end) } label: { Label(d("p2.links.antennaFor", ["name": end.title]), systemImage: "antenna.radiowaves.left.and.right") }
                    }
                    Spacer()
                }
                .padding(14)
            }
        }
    }

    private func dir(_ x: LinkDirection) -> String {
        [x.phyRateBps > 0 ? WirelessLinksRPC.rate(x.phyRateBps) : "", x.modulation?.label ?? "",
         x.capacityBps > 0 ? d("p2.links.capacity", ["v": WirelessLinksRPC.rate(x.capacityBps)]) : "",
         x.airtimePercent.map { d("p2.links.airtime", ["p": "\(Int($0.rounded()))"]) } ?? ""]
            .filter { !$0.isEmpty && $0 != "—" }.joined(separator: " · ")
    }

    private func endColumn(_ e: LinkEnd, title: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(WTColor.textSecondary)
            Text(e.title).font(.body.weight(.semibold))
            Text([e.model, e.role, e.ip].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(WTColor.textSecondary)
            if let s = e.signalDbm {
                let tone = WirelessLink.signalTone(s)
                HStack(spacing: 4) {
                    Image(systemName: ToneLabel.symbol(tone)).foregroundStyle(ToneLabel.color(tone)).font(.caption)
                    Text(d("p2.links.signal", ["v": fmt(s, "dBm")]) + (e.chains.count > 1 ? " (" + e.chains.map { fmt($0) }.joined(separator: " / ") + ")" : ""))
                        .font(.callout.monospacedDigit())
                }
            }
            let extra = [e.noiseDbm.map { d("p2.links.noise", ["v": fmt($0, "dBm")]) }, e.snrDb.map { "SNR " + fmt($0, "dB") },
                         e.ccqPercent.map { "CCQ " + fmt($0, "%") }, e.txPowerDbm.map { d("p2.links.tx", ["v": fmt($0, "dBm")]) },
                         e.antenna?.gainDbi.map { d("p2.links.gain", ["v": fmt($0, "dBi", digits: 1)]) },
                         e.antenna?.heightM.map { d("p2.links.height", ["v": fmt($0, "m", digits: 1)]) }].compactMap { $0 }
            if !extra.isEmpty { Text(extra.joined(separator: " · ")).font(.caption).foregroundStyle(WTColor.textSecondary) }
            if e.stale { Label(d("p2.links.stale"), systemImage: "clock.badge.exclamationmark").font(.caption).foregroundStyle(.orange) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The access point's recorded history for this station: signal and noise
/// on one dBm axis.
struct LinkHistoryChart: View {
    let history: WiFiHistory
    let d: DeviceStrings

    var body: some View {
        let signal = history.series(.signal).map { HistoryPoint(time: $0.time, value: $0.value, series: d("p2.links.signalShort")) }
        let noise = history.series(.noise).map { HistoryPoint(time: $0.time, value: $0.value, series: d("p2.links.noiseShort")) }
        VStack(alignment: .leading, spacing: 6) {
            Text(d("p2.links.history")).font(.subheadline.weight(.semibold))
            HistoryChart(points: signal + noise, format: { "\(Int($0.rounded())) dBm" })
                .frame(height: 140)
        }
    }
}

/// The tenant's antenna inputs for one end (web: LinkAntennaForm).
struct AntennaForm: View {
    let end: LinkEnd
    let d: DeviceStrings
    let api: any DeviceAPI
    let done: (Bool) -> Void
    @State private var gain = ""
    @State private var height = ""
    @State private var power = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(d("p2.links.antennaFor", ["name": end.title])).font(.headline)
            Text(d("p2.links.antennaHint")).font(.subheadline).foregroundStyle(WTColor.textSecondary).fixedSize(horizontal: false, vertical: true)
            field(d("p2.links.gainLabel"), $gain, placeholder: end.antennaGainDbi.map { fmt($0, digits: 1) } ?? "dBi")
            field(d("p2.links.heightLabel"), $height, placeholder: "m")
            field(d("p2.links.powerLabel"), $power, placeholder: end.txPowerDbm.map { fmt($0) } ?? "dBm")
            if let error {
                ErrorCard(title: d("p2.links.saveError"), message: error, retryTitle: nil, helpTitle: d("common.getHelp"))
            }
            HStack {
                if end.antenna != nil {
                    Button(d("p2.links.clear"), role: .destructive) { Task { await save(nil) } }.disabled(saving)
                }
                Spacer()
                Button(d("m.cancel")) { done(false) }.keyboardShortcut(.cancelAction)
                Button(d("m.save")) {
                    let input = LinkAntennaInput(gainDbi: Self.number(gain), heightM: Self.number(height), txPowerDbm: Self.number(power))
                    Task { await save(input) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(saving || [gain, height, power].contains { !$0.isEmpty && Self.number($0) == nil }
                          || Self.number(gain).map { $0 < -10 || $0 > 60 } == true
                          || Self.number(height).map { $0 < 0 || $0 > 1000 } == true
                          || Self.number(power).map { $0 < -30 || $0 > 60 } == true)
                if saving { ProgressView().controlSize(.small) }
            }
        }
        .padding(20)
        .dsSheetFrame(minWidth: 360)
        .onAppear {
            gain = end.antenna?.gainDbi.map { String($0) } ?? ""
            height = end.antenna?.heightM.map { String($0) } ?? ""
            power = end.antenna?.txPowerDbm.map { String($0) } ?? ""
        }
    }

    static func number(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        return t.isEmpty ? nil : Double(t)
    }

    private func field(_ label: String, _ text: Binding<String>, placeholder: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder).frame(width: 120)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
        }
    }

    private func save(_ input: LinkAntennaInput?) async {
        saving = true
        defer { saving = false }
        do {
            _ = try await api.saveLinkAntenna(deviceID: end.peerID, input)
            done(true)
        } catch {
            self.error = DevicePageModelMessage.text(error)
        }
    }
}
