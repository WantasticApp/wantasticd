import Charts
import SwiftUI
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// The Fiber tab (web: WuspFiberTab.svelte on an OLT, WuspOnuTab.svelte on
// an ONU). One parsed snapshot; writes through the page model; nothing on
// a timer.

public struct FiberTab: View {
    let d: DeviceStrings
    let device: Peer
    let page: DevicePageModel

    public init(d: DeviceStrings, device: Peer, page: DevicePageModel) {
        self.d = d
        self.device = device
        self.page = page
    }

    public var body: some View {
        let data = page.data ?? DeviceData()
        if let olt = data.olt {
            OLTFiberView(olt: olt, page: page, d: d, canEdit: device.viewerCanWrite)
        } else if let onu = data.onu {
            ONUFiberView(onu: onu, page: page, d: d)
        } else {
            ContentUnavailableView(d("state.noData"), systemImage: "cable.connector.horizontal")
        }
    }
}

// MARK: - OLT

struct OLTFiberView: View {
    let olt: OLTOverview
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool

    enum Section: String, CaseIterable, Identifiable {
        case onus, ports, optics, profiles, logs, settings
        var id: String { rawValue }
    }

    @State private var section: Section = .onus
    @State private var portFilter = ""
    @State private var search = ""
    @State private var expanded: Set<Int> = []
    @State private var confirm: ConfirmRequest?
    @State private var results: [Int: (String, Tone)] = [:]
    @State private var notice: (String, Tone)?
    @State private var descDraft: [Int: String] = [:]
    @State private var shown = 50

    private var editable: Bool { canEdit && olt.live }

    var body: some View {
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            hero
            Picker(d("p2.fiber.section"), selection: $section) {
                ForEach(sections) { s in Text(d("p2.fiber." + s.rawValue)).tag(s) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if let notice { ActionNotice(text: notice.0, tone: notice.1) }
            Group {
                switch section {
                case .onus: onuList
                case .ports: portsView
                case .optics: opticsView
                case .profiles: profilesView
                case .logs: logsView
                case .settings: OLTControlsPanel(olt: olt, page: page, d: d, canEdit: canEdit)
                }
            }
            .transition(.opacity)
        }
        .animation(.easeOut(duration: 0.15), value: section)
        .confirmSheet($confirm, d: d)
    }

    private var sections: [Section] {
        Section.allCases.filter { s in
            switch s {
            case .optics: return olt.onus.contains { $0.rxDbm != nil }
            case .profiles: return !olt.lineProfiles.isEmpty || !olt.provisioned.isEmpty
            case .logs: return !olt.alarms.isEmpty || !olt.syslog.isEmpty || olt.offers("Management.Log.Clear")
            default: return true
            }
        }
    }

    // MARK: Hero

    private var hero: some View {
        let a = olt.attention
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(d("p2.olt.title")).font(.title3.weight(.semibold))
                Spacer()
                ToneLabel(text: d.or("p2.olt.status." + (olt.status.isEmpty ? "unknown" : olt.status), olt.status), tone: statusTone)
            }
            if !olt.statusDetail.isEmpty, !olt.live {
                Text(olt.statusDetail).font(.subheadline).foregroundStyle(WTColor.textSecondary)
            }
            HStack(alignment: .top, spacing: 24) {
                figure(d("p2.olt.onusOnline"), "\(olt.onlineONUs) / \(olt.totalONUs)")
                if a.offline > 0 { figure(d("p2.olt.offline"), "\(a.offline)", tone: .bad) }
                if a.weak + a.critical > 0 { figure(d("p2.olt.weak"), "\(a.weak + a.critical)", tone: a.critical > 0 ? .bad : .warn) }
                figure(d("p2.olt.ponPorts"), "\(olt.ponPorts.filter(\.up).count) / \(olt.ponPorts.count)")
            }
            let health: [(String, String, Tone)] = [
                (d("p2.olt.temp"), fmt(olt.temperatureC, "°C"), OLTOptics.temperatureTone(olt.temperatureC, high: olt.alarmHighC)),
                (d("p2.olt.ponTemp"), fmt(olt.ponTemperatureC, "°C"), OLTOptics.temperatureTone(olt.ponTemperatureC, high: olt.alarmHighC)),
                (d("p2.olt.fan"), fmt(olt.fanRpm, "rpm"), .muted),
                (d("p2.olt.cpu"), fmt(olt.cpuPercent, "%"), OLTOptics.loadTone(olt.cpuPercent)),
                (d("p2.olt.memory"), fmt(olt.memoryPercent, "%"), OLTOptics.loadTone(olt.memoryPercent)),
                (d("p2.olt.uptime"), OLTOptics.uptime(olt.uptimeS), .muted),
            ].filter { $0.1 != "—" }
            if !health.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading, spacing: 8) {
                    ForEach(health, id: \.0) { h in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.0).font(.caption).foregroundStyle(WTColor.textSecondary)
                            HStack(spacing: 4) {
                                if h.2 == .warn || h.2 == .bad { Image(systemName: ToneLabel.symbol(h.2)).foregroundStyle(ToneLabel.color(h.2)).font(.caption) }
                                Text(h.1).font(.body.monospacedDigit()).contentTransition(.numericText())
                            }
                        }
                    }
                }
            }
            if let at = olt.lastCollect {
                Text(d("p2.collected", ["when": at.formatted(.relative(presentation: .named))])).font(.caption).foregroundStyle(WTColor.textSecondary)
            }
        }
        .wtCard(radius: 16)
    }

    private var statusTone: Tone {
        switch olt.status {
        case "ok": return .good
        case "disabled", "not_installed", "": return .muted
        default: return .bad
        }
    }

    private func figure(_ label: String, _ value: String, tone: Tone = .muted) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(WTColor.textSecondary)
            HStack(spacing: 4) {
                if tone == .bad || tone == .warn { Image(systemName: ToneLabel.symbol(tone)).foregroundStyle(ToneLabel.color(tone)) }
                Text(value).font(.title3.weight(.semibold).monospacedDigit()).contentTransition(.numericText())
            }
        }
    }

    // MARK: ONUs

    private var onuList: some View {
        let list = olt.onus(port: portFilter, search: search)
        return MacSection(d("p2.olt.onus", ["n": "\(list.count)"]), accessory: {
            HStack {
                Picker(d("p2.olt.port"), selection: $portFilter) {
                    Text(d("p2.olt.allPorts")).tag("")
                    ForEach(olt.ponPorts) { p in Text(p.name).tag(p.name) }
                }
                .frame(maxWidth: 160)
                TextField(d("p2.search"), text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
            }
        }) {
            if list.isEmpty {
                Text(d("p2.none")).font(.subheadline).foregroundStyle(WTColor.textSecondary).padding(14)
            }
            ForEach(Array(list.prefix(shown).enumerated()), id: \.element.id) { i, onu in
                if i > 0 { RowDivider() }
                onuRow(onu)
            }
            if list.count > shown {
                Button(d("p2.showMore", ["n": "\(min(50, list.count - shown))"])) { shown += 50 }
                    .buttonStyle(.borderless).padding(14)
            }
        }
    }

    @ViewBuilder
    private func onuRow(_ onu: OLTONU) -> some View {
        let tone = OLTOptics.onuTone(onu)
        let grade = OLTOptics.grade(onu.rxDbm)
        let prov = olt.provisioning(onu)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Button {
                    if expanded.contains(onu.index) { expanded.remove(onu.index) } else { expanded.insert(onu.index) }
                } label: {
                    Image(systemName: expanded.contains(onu.index) ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(WTColor.textSecondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(d("p2.details"))
                VStack(alignment: .leading, spacing: 2) {
                    Text([onu.onuID, prov?.desc].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                        .font(.body.weight(.medium))
                    Text([onu.serial, onu.model].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption.monospaced()).foregroundStyle(WTColor.textSecondary)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    ToneLabel(text: onu.enabled ? d.or("p2.olt.onu." + (onu.status.isEmpty ? "unknown" : onu.status), onu.status) : d("p2.olt.onu.disabled"), tone: tone)
                    if onu.rxDbm != nil {
                        Text("\(OLTOptics.dbm(onu.rxDbm)) · \(d("p2.optics." + grade.rawValue))")
                            .font(.caption.monospacedDigit()).foregroundStyle(ToneLabel.color(OLTOptics.tone(grade)))
                    }
                }
                if editable && !onu.onuID.isEmpty { actions(onu, prov: prov) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            if let r = results[onu.index] { ActionNotice(text: r.0, tone: r.1) }
            if expanded.contains(onu.index) { onuDetail(onu, prov: prov) }
        }
    }

    private func actions(_ onu: OLTONU, prov: OLTProvisioned?) -> some View {
        Menu {
            ForEach(OLTONUAction.allCases.filter { a in
                (a == .enable ? !onu.enabled : (a == .disable ? onu.enabled : true)) && olt.canRun(a.op)
            }) { a in
                Button(d("p2.olt.act." + a.rawValue), role: a.destructive ? .destructive : nil) {
                    let name = onu.serial.isEmpty ? onu.onuID : "\(onu.onuID) · \(onu.serial)"
                    confirm = ConfirmRequest(title: d("p2.olt.act." + a.rawValue + ".title", ["onu": name]),
                                             message: d("p2.olt.act." + a.rawValue + ".body"), action: d("p2.olt.act." + a.rawValue),
                                             destructive: a.destructive) {
                        results[onu.index] = operateNotice(await page.operate(a.command, inputs: a.inputs(onu), key: "onu-\(onu.index)"),
                                                           page: page, d: d)
                    }
                }
            }
            if prov != nil, olt.offers("ProvisionedONU.Delete", schema: olt.schema) {
                Divider()
                Button(d("p2.olt.deauth"), role: .destructive) {
                    confirm = ConfirmRequest(title: d("p2.olt.deauth.title", ["onu": onu.onuID]), message: d("p2.olt.deauth.body"),
                                             action: d("p2.olt.deauth"), typed: "DELETE") {
                        let cmd = OLTOverview.prefix + "ProvisionedONU.Delete()"
                        let r = await page.operate(cmd, inputs: [WUSPParam(OLTControlSchema.inputPath(cmd, "OnuID"), onu.onuID)],
                                                   key: "onu-\(onu.index)")
                        results[onu.index] = operateNotice(r, page: page, d: d)
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .accessibilityLabel(d("m.users.actions"))
    }

    @ViewBuilder
    private func onuDetail(_ onu: OLTONU, prov: OLTProvisioned?) -> some View {
        let rows: [(String, String)] = [
            (d("p2.olt.port"), onu.port), (d("p2.olt.tx"), OLTOptics.dbm(onu.txDbm)), (d("p2.olt.distance"), OLTOptics.distance(onu.distanceM)),
            (d("p2.olt.uptime"), OLTOptics.uptime(onu.uptimeS)), (d("p2.olt.voltage"), fmt(onu.voltage, "V", digits: 2)),
            (d("p2.olt.bias"), fmt(onu.biasMa, "mA", digits: 1)), (d("p2.olt.temp"), fmt(onu.temperatureC, "°C")),
            (d("p2.olt.runState"), onu.runState), (d("p2.olt.config"), onu.configState),
            (d("p2.olt.eth"), onu.ethUp.map { $0 ? d("p2.up") : d("p2.down") } ?? ""), (d("p2.olt.downCause"), onu.lastDownCause),
            (d("p2.olt.lineProfile"), prov?.lineID ?? ""), (d("p2.olt.mode"), prov?.mode ?? ""),
        ].filter { !$0.1.isEmpty && $0.1 != "—" }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows, id: \.0) { ValueRow(label: $0.0, value: $0.1, mono: true) }
            if let prov, editable {
                descEditor(onu, prov: prov)
                lineEditor(onu, prov: prov)
            }
        }
        .padding(.leading, 24)
        .background(WTColor.hairline.opacity(0.25))
    }

    private func descEditor(_ onu: OLTONU, prov: OLTProvisioned) -> some View {
        MacRow(d("p2.olt.desc")) {
            TextField(d("p2.olt.desc"), text: Binding(get: { descDraft[onu.index] ?? prov.desc }, set: { descDraft[onu.index] = String($0.prefix(32)) }))
                .textFieldStyle(.roundedBorder).frame(maxWidth: 200)
            Button(d("m.save")) {
                let value = (descDraft[onu.index] ?? prov.desc).trimmingCharacters(in: .whitespaces)
                Task {
                    let o = await page.set([WUSPParam(prov.prefix + "Desc", value)], key: "onu-\(onu.index)")
                    results[onu.index] = o.isFailure ? (writeErrorText(o.message ?? "", d), .bad)
                        : (olt.autoSave == false ? d("p2.olt.unsaved") : d("m.notice.saved"), olt.autoSave == false ? .warn : .good)
                    descDraft[onu.index] = nil
                }
            }
            .disabled(descDraft[onu.index] == nil || descDraft[onu.index] == prov.desc)
        }
    }

    @ViewBuilder
    private func lineEditor(_ onu: OLTONU, prov: OLTProvisioned) -> some View {
        let ids = olt.lineProfiles.map(\.profileID).filter { !$0.isEmpty }
        if !ids.isEmpty {
            MacRow(d("p2.olt.lineProfile")) {
                Picker(d("p2.olt.lineProfile"), selection: Binding(get: { prov.lineID }, set: { to in
                    guard to != prov.lineID else { return }
                    confirm = ConfirmRequest(title: d("p2.olt.reprovision.title", ["onu": onu.onuID]),
                                             message: d("p2.olt.reprovision.body"), action: d("m.apply"),
                                             lines: ["\(prov.lineID.isEmpty ? "—" : prov.lineID) → \(to)"]) {
                        let o = await page.set([WUSPParam(prov.prefix + "LineID", to)], key: "onu-\(onu.index)")
                        results[onu.index] = o.isFailure ? (writeErrorText(o.message ?? "", d), .bad) : (d("m.notice.saved"), .good)
                    }
                })) {
                    ForEach(ids.contains(prov.lineID) || prov.lineID.isEmpty ? ids : [prov.lineID] + ids, id: \.self) { id in
                        Text(olt.lineProfiles.first { $0.profileID == id }.map { "\(id) · \($0.name)" } ?? id).tag(id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
            }
        }
    }

    // MARK: Ports

    private var portsView: some View {
        MacSection(d("p2.olt.ports")) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading, spacing: 10) {
                ForEach(olt.ports) { p in
                    Button {
                        if p.type == "pon" {
                            portFilter = portFilter == p.name ? "" : p.name
                            section = .onus
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: p.up ? "circle.fill" : "circle").font(.system(size: 8))
                                    .foregroundStyle(p.up ? WTTint.direct.text : WTColor.textSecondary)
                                Text(p.name).font(.body.weight(.medium))
                            }
                            Text([p.type.uppercased(), p.up ? d("p2.up") : d("p2.down"), OLTOptics.speed(p.speedMbps)]
                                .filter { $0 != "—" }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(WTColor.textSecondary)
                            if p.type == "pon" {
                                Text(d("p2.olt.portOnus", ["on": "\(p.onlineONUs)", "all": "\(p.totalONUs)"])).font(.caption)
                            }
                            if !p.enabled { Text(d("p2.olt.portDisabled")).font(.caption).foregroundStyle(.orange) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(WTColor.hairline.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(p.type == "pon" ? d("p2.olt.portHint") : "")
                }
            }
            .padding(14)
        }
    }

    // MARK: Optics

    private var opticsView: some View {
        let ports = olt.ponPorts.map(\.name)
        return VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            ForEach(ports, id: \.self) { port in
                let points = olt.onus.filter { $0.port == port && $0.status == "online" && $0.rxDbm != nil }
                if !points.isEmpty {
                    MacSection(d("p2.olt.rxOn", ["port": port])) {
                        Chart {
                            RuleMark(y: .value("dBm", -24)).foregroundStyle(.orange.opacity(0.6)).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            RuleMark(y: .value("dBm", -27)).foregroundStyle(WTColor.danger.opacity(0.6)).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            ForEach(points) { o in
                                PointMark(x: .value(d("p2.olt.onu"), o.onuID.isEmpty ? "#\(o.index)" : o.onuID), y: .value("dBm", o.rxDbm ?? 0))
                                    .foregroundStyle(ToneLabel.color(OLTOptics.tone(OLTOptics.grade(o.rxDbm))))
                                    .symbolSize(40)
                            }
                        }
                        .chartYScale(domain: -32 ... -4)
                        .chartYAxisLabel("dBm")
                        .chartXAxis(points.count > 16 ? .hidden : .automatic)
                        .frame(height: 160)
                        .padding(14)
                        Text(d("p2.olt.rxBands")).font(.caption).foregroundStyle(WTColor.textSecondary).padding([.horizontal, .bottom], 14)
                    }
                }
            }
        }
    }

    // MARK: Profiles

    private var profilesView: some View {
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            if !olt.lineProfiles.isEmpty {
                MacSection(d("p2.olt.lineProfiles")) {
                    ForEach(Array(olt.lineProfiles.enumerated()), id: \.element.id) { i, p in
                        if i > 0 { RowDivider() }
                        MacRow("\(p.profileID) · \(p.name)", detail: [p.ontType, p.mappingMode, p.trafficMode].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                }
            }
            if !olt.provisioned.isEmpty {
                MacSection(d("p2.olt.provisioned", ["n": "\(olt.provisioned.count)"])) {
                    ForEach(Array(olt.provisioned.prefix(200).enumerated()), id: \.element.id) { i, p in
                        if i > 0 { RowDivider() }
                        MacRow(p.onuID + (p.desc.isEmpty ? "" : " · \(p.desc)"),
                               detail: [p.mode, p.info, p.lineID.isEmpty ? "" : d("p2.olt.lineProfile") + " " + p.lineID].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                }
            }
        }
    }

    // MARK: Logs

    private var logsView: some View {
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            if !olt.alarms.isEmpty {
                MacSection(d("p2.olt.alarms")) {
                    ForEach(Array(olt.alarms.suffix(100).reversed().enumerated()), id: \.element.id) { i, a in
                        if i > 0 { RowDivider() }
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            ToneLabel(text: a.severity.isEmpty ? "—" : a.severity, tone: OLTOptics.severityTone(a.severity))
                            Text(a.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            if let t = a.time { Text(t.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(WTColor.textSecondary) }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 6)
                    }
                }
            }
            MacSection(d("p2.olt.syslog"), accessory: {
                if editable && olt.offers("Management.Log.Clear", schema: olt.schema) {
                    Button(d("p2.olt.clearLog"), role: .destructive) {
                        confirm = ConfirmRequest(title: d("p2.olt.clearLog.title"), message: d("p2.olt.clearLog.body"),
                                                 action: d("p2.olt.clearLog"), typed: "CLEAR") {
                            notice = operateNotice(await page.operate(OLTOverview.prefix + "Management.Log.Clear()", key: "olt-log"), page: page, d: d)
                        }
                    }
                }
            }) {
                if olt.syslog.isEmpty { Text(d("p2.none")).font(.subheadline).foregroundStyle(WTColor.textSecondary).padding(14) }
                ForEach(Array(olt.syslog.suffix(200).reversed().enumerated()), id: \.element.id) { i, e in
                    if i > 0 { RowDivider() }
                    VStack(alignment: .leading, spacing: 2) {
                        Text([e.time, e.type].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(WTColor.textSecondary)
                        Text(e.message).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 6)
                }
            }
        }
    }
}
