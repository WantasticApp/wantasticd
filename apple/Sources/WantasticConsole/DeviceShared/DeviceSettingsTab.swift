import SwiftUI
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// The WUSP Settings tab (DEVICE_PARITY.md): the web console's Settings cards
// as native rows. A control writes only when the device reports its path
// writable and the viewer may change the device; everything else reads.
// Reboot, factory reset, deletes and account changes ask first.

/// The result of the last write: an error card with Get help, or a short
/// confirmation.
struct WriteFeedback: View {
    let page: DevicePageModel
    let d: DeviceStrings

    var body: some View {
        if let error = page.writeError {
            ErrorCard(title: d("m.writeFailed"), message: errorText(error), retryTitle: d("m.dismiss"),
                      helpTitle: d("common.getHelp")) { page.clearWriteStatus() }
        } else if let notice = page.writeNotice {
            Label(d("m.notice." + notice), systemImage: notice == "pending" ? "clock" : "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(notice == "pending" ? WTColor.textSecondary : WTTint.direct.text)
                .transition(.opacity)
        }
    }

    private func errorText(_ error: String) -> String { writeErrorText(error, d) }
}

/// A write error as shown: the model's codes in words, the device's own
/// message otherwise.
func writeErrorText(_ error: String, _ d: DeviceStrings) -> String {
    switch error {
    case "timeout": return d("m.error.timeout")
    case "offline": return d("m.error.offline")
    case "notKept": return d("m.error.notKept")
    case "notConfirmed": return d("m.error.notConfirmed")
    default: return error
    }
}

/// Why the write on this row failed, with Get help, right under the row.
struct InlineWriteError: View {
    let page: DevicePageModel
    let key: String
    let d: DeviceStrings
    /// Match every key under `key` (a whole card).
    var prefix = false

    var body: some View {
        if let failed = page.failedKey, prefix ? failed.hasPrefix(key) : failed == key, let error = page.writeError {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WTColor.danger)
                Text(writeErrorText(error, d)).font(.subheadline).foregroundStyle(WTColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                WTGetHelpButton(d("common.getHelp"), style: .link)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }
}

/// A switch that writes `true`/`false` to one path.
struct SettingToggleRow: View {
    let title: String
    var detail: String?
    let value: Bool?
    let path: String
    let writable: Bool
    let page: DevicePageModel
    let d: DeviceStrings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            InlineWriteError(page: page, key: path, d: d)
        }
    }

    private var row: some View {
        MacRow(title, detail: detail) {
            if page.isWriting(path) { ProgressView().controlSize(.small) }
            if writable {
                Toggle(title, isOn: Binding(get: { value ?? false }, set: { new in
                    Task { await page.set([WUSPParam(path, new ? "true" : "false")], key: path) }
                }))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(page.isWriting(path))
            } else {
                Text(value.map { $0 ? d("common.on") : d("common.off") } ?? "—").foregroundStyle(WTColor.textSecondary)
            }
        }
    }
}

/// A text value with Save. `check` returns a problem to show instead of
/// writing.
struct SettingTextRow: View {
    let title: String
    var detail: String?
    let value: String
    let path: String
    let writable: Bool
    let page: DevicePageModel
    let d: DeviceStrings
    var mono = false
    var width: CGFloat = 240
    var check: ((String) -> String?)?
    @State private var draft: String?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            InlineWriteError(page: page, key: path, d: d)
        }
    }

    private var row: some View {
        MacRow(title, detail: problem ?? detail) {
            if page.isWriting(path) { ProgressView().controlSize(.small) }
            if writable {
                TextField(title, text: Binding(get: { draft ?? value }, set: { draft = $0; problem = nil }))
                    .textFieldStyle(.roundedBorder)
                    .font(mono ? .body.monospaced() : .body)
                    .frame(width: width)
                    .onSubmit(save)
                Button(d("m.save"), action: save)
                    .disabled(draft == nil || draft == value || page.isWriting(path))
            } else {
                Text(value.isEmpty ? "—" : value)
                    .font(mono ? .body.monospaced() : .body)
                    .foregroundStyle(WTColor.textSecondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func save() {
        guard let next = draft, next != value else { return }
        if let issue = check?(next) {
            problem = issue
            return
        }
        Task {
            let outcome = await page.set([WUSPParam(path, next)], key: path)
            if outcome.accepted { draft = nil }
        }
    }
}

/// A choice that writes as soon as it changes.
struct SettingPickerRow: View {
    let title: String
    let value: String
    let options: [String]
    var label: (String) -> String = { $0 }
    let path: String
    let writable: Bool
    let page: DevicePageModel
    let d: DeviceStrings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            InlineWriteError(page: page, key: path, d: d)
        }
    }

    private var row: some View {
        MacRow(title) {
            if page.isWriting(path) { ProgressView().controlSize(.small) }
            if writable && !options.isEmpty {
                Picker(title, selection: Binding(get: { value }, set: { new in
                    guard new != value else { return }
                    Task { await page.set([WUSPParam(path, new)], key: path) }
                })) {
                    ForEach(options.contains(value) || value.isEmpty ? options : [value] + options, id: \.self) { Text(label($0)).tag($0) }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
                .disabled(page.isWriting(path))
            } else {
                Text(value.isEmpty ? "—" : label(value)).foregroundStyle(WTColor.textSecondary)
            }
        }
    }
}

public struct DeviceSettingsTab: View {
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
        let s = data.settings
        let canEdit = device.viewerCanWrite
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            WriteFeedback(page: page, d: d)
            if !canEdit {
                Label(d("m.readOnlyShare"), systemImage: "lock").font(.subheadline).foregroundStyle(WTColor.textSecondary)
            }
            if let time = s.time { TimeCard(time: time, page: page, d: d, canEdit: canEdit) }
            if let dns = s.agentDNS { AgentDNSCard(dns: dns, page: page, d: d, canEdit: canEdit) }
            if !s.dnsServers.isEmpty {
                MacSection(d("m.dnsServers")) {
                    ForEach(Array(s.dnsServers.enumerated()), id: \.element.id) { i, server in
                        if i > 0 { RowDivider() }
                        SettingTextRow(title: "\(i + 1)", detail: server.status, value: server.address, path: server.path,
                                       writable: canEdit && server.writable, page: page, d: d, mono: true,
                                       check: { WUSPSettings.isIPAddress($0) ? nil : d("m.dns.invalid", ["value": $0]) })
                    }
                }
            }
            if !s.dhcpPools.isEmpty { DHCPCard(pools: s.dhcpPools, page: page, d: d, canEdit: canEdit) }
            if let exit = s.exitNode { ExitNodeCard(exit: exit, page: page, d: d, canEdit: canEdit) }
            if !s.radios.isEmpty || !s.ssids.isEmpty { WiFiSettingsCard(settings: s, page: page, d: d, canEdit: canEdit) }
            if !s.firewall.isEmpty { FirewallRulesCard(chains: s.firewall, page: page, d: d, canEdit: canEdit) }
            ForEach(s.cellular) { modem in CellularControlCardView(modem: modem, page: page, d: d, canEdit: canEdit) }
            // The OLT's six settings cards (SettingsOlt*.svelte): the
            // schema-driven controls, scoped to each card's part of the model.
            if let olt = data.olt { OLTSettingsCards(olt: olt, page: page, d: d, canEdit: canEdit) }
            if let onu = data.onu { ONUSettingsCards(onu: onu, page: page, d: d, canEdit: canEdit) }
            if data.users.isPresent || s.osUsersEnable != nil {
                AccountsCard(users: data.users, settings: s, page: page, d: d, canEdit: canEdit)
            }
            if s.neighborsEnable != nil {
                MacSection(d("m.lan")) {
                    // The web's SettingsNeighbors: the one control the model has.
                    SettingToggleRow(title: d("m.lan.manage"), detail: s.neighborsStatus ?? d("m.lan.manageHint"),
                                     value: s.neighborsEnable, path: "Device.WUSP_Neighbors.Enable", writable: canEdit,
                                     page: page, d: d)
                }
            }
            if s.hasOperations { OperationsCard(page: page, d: d, canEdit: canEdit) }
        }
        .animation(.easeOut(duration: 0.15), value: page.writeNotice)
        .task { await page.loadAccessIfNeeded() }
    }
}

// MARK: - Clock, DNS, DHCP, exit node

struct TimeCard: View {
    let time: TimeClientControl
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool

    var body: some View {
        MacSection(d("m.time")) {
            SettingToggleRow(title: d("m.time.enable"), detail: time.status, value: time.enabled, path: time.enablePath,
                             writable: canEdit && time.enableWritable, page: page, d: d)
            RowDivider()
            SettingTextRow(title: d("m.time.servers"), detail: d("m.time.serversHint"), value: time.servers.joined(separator: ", "),
                           path: time.serversPath, writable: canEdit && time.serversWritable, page: page, d: d, mono: true,
                           width: 300, check: { WUSPSettings.list($0).isEmpty ? d("m.time.empty") : nil })
        }
    }
}

/// Device.WUSP_DNS: automatic, or up to four manual servers.
struct AgentDNSCard: View {
    let dns: AgentDNSControl
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool
    @State private var manual: Bool?
    @State private var servers: [String]?
    @State private var entry = ""
    @State private var problem: String?

    var body: some View {
        let isManual = manual ?? dns.manual
        let list = servers ?? dns.servers
        let changed = isManual != dns.manual || (isManual && list != dns.servers)
        MacSection(d("m.dns")) {
            MacRow(d("m.dns.mode"), detail: dns.effective.isEmpty ? nil : d("m.dns.effective", ["list": dns.effective.joined(separator: ", ")])) {
                Picker(d("m.dns.mode"), selection: Binding(get: { isManual }, set: { manual = $0 })) {
                    Text(d("m.dns.automatic")).tag(false)
                    Text(d("m.dns.manual")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .disabled(!canEdit || !dns.supported)
            }
            if isManual {
                ForEach(list, id: \.self) { server in
                    RowDivider()
                    MacRow(server) {
                        if canEdit {
                            Button(role: .destructive) { servers = list.filter { $0 != server } } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help(d("m.remove"))
                        }
                    }
                }
                if canEdit && list.count < AgentDNSControl.maxServers {
                    RowDivider()
                    MacRow(d("m.dns.add"), detail: problem) {
                        TextField("1.1.1.1", text: $entry).textFieldStyle(.roundedBorder).frame(width: 200).onSubmit(add)
                        Button(d("m.add"), action: add).disabled(entry.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            if canEdit && changed {
                RowDivider()
                HStack {
                    Spacer()
                    Button(d("m.cancel")) { manual = nil; servers = nil; problem = nil }
                    Button(d("m.apply")) { apply(isManual: isManual, list: list) }
                        .buttonStyle(.borderedProminent)
                        .disabled(page.isWriting(dns.serversPath))
                }
                .padding(10)
            }
            InlineWriteError(page: page, key: dns.serversPath, d: d)
        }
    }

    private func add() {
        let value = entry.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        guard WUSPSettings.isIPAddress(value) else { problem = d("m.dns.invalid", ["value": value]); return }
        var next = servers ?? dns.servers
        if !next.contains(value) { next.append(value) }
        servers = Array(next.prefix(AgentDNSControl.maxServers))
        entry = ""
        problem = nil
    }

    private func apply(isManual: Bool, list: [String]) {
        if isManual && list.isEmpty { problem = d("m.dns.emptyManual"); return }
        // The agent reads an empty list as "automatic".
        let value = isManual ? list.joined(separator: ",") : ""
        Task {
            if await page.set([WUSPParam(dns.serversPath, value)], key: dns.serversPath).accepted {
                manual = nil
                servers = nil
            }
        }
    }
}

struct DHCPCard: View {
    let pools: [DhcpPoolControl]
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool

    var body: some View {
        MacSection(d("m.dhcp")) {
            ForEach(Array(pools.enumerated()), id: \.element.id) { i, pool in
                if i > 0 { RowDivider() }
                let range = [pool.minAddress, pool.maxAddress].compactMap { $0 }.joined(separator: " – ")
                SettingToggleRow(title: d("m.dhcp.pool", ["n": "\(pool.id)"]),
                                 detail: [range, pool.interfaceRef ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
                                 value: pool.enabled, path: pool.enablePath, writable: canEdit && pool.enableWritable, page: page, d: d)
                RowDivider(inset: 28)
                SettingTextRow(title: d("m.dhcp.lease"), detail: d("m.dhcp.leaseHint"), value: pool.leaseSeconds,
                               path: pool.leasePath, writable: canEdit && pool.leaseWritable, page: page, d: d, mono: true,
                               width: 120, check: { Int($0) == nil ? d("m.number") : nil })
            }
        }
    }
}

struct ExitNodeCard: View {
    let exit: ExitNodeControl
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool
    @State private var choice: String?

    var body: some View {
        let selected = choice ?? exit.using
        MacSection(d("m.exit")) {
            if exit.offerSupported {
                SettingToggleRow(title: d("m.exit.offer"),
                                 detail: exit.offerError ?? (exit.offering ? d("m.exit.users", ["n": "\(exit.activeUsers)"]) : nil),
                                 value: exit.offering, path: exit.offerPath, writable: canEdit, page: page, d: d)
            }
            if exit.useSupported {
                if exit.offerSupported { RowDivider() }
                MacRow(d("m.exit.use"), detail: useDetail) {
                    Picker(d("m.exit.use"), selection: Binding(get: { selected }, set: { choice = $0 })) {
                        Text(d("m.exit.off")).tag("")
                        if !exit.using.isEmpty, !exit.candidates.contains(where: { $0.ip == exit.using }) {
                            Text(exit.useHostname.map { "\($0) (\(exit.using))" } ?? exit.using).tag(exit.using)
                        }
                        ForEach(exit.candidates) { c in
                            Text(candidateLabel(c)).tag(c.ip)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    .disabled(!canEdit)
                    if canEdit && selected != exit.using {
                        Button(d("m.apply")) {
                            Task {
                                if await page.set([WUSPParam(exit.usePathKey, selected)], key: exit.usePathKey).accepted { choice = nil }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(page.isWriting(exit.usePathKey))
                    }
                }
                InlineWriteError(page: page, key: exit.usePathKey, d: d)
            }
        }
    }

    private var useDetail: String? {
        guard !exit.using.isEmpty else { return nil }
        var parts = [d("m.exit.state." + exit.useState)]
        if let p = exit.usePath, p == "direct" || p == "relay" { parts.append(d("m.exit.path." + p)) }
        if let r = exit.useReason { parts.append(r) }
        return parts.joined(separator: " · ")
    }

    private func candidateLabel(_ c: ExitNodeControl.Candidate) -> String {
        let name = c.hostname.map { "\($0) (\(c.ip))" } ?? c.ip
        if !c.online { return name + " · " + d("m.exit.offline") }
        return name
    }
}

// MARK: - Wi-Fi

struct WiFiSettingsCard: View {
    let settings: WUSPSettings
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            ForEach(settings.radios) { r in
                MacSection(r.name + (r.band.map { " · \($0)" } ?? "")) {
                    SettingToggleRow(title: d("m.wifi.radio"), detail: r.status, value: r.enabled, path: r.path("Enable"),
                                     writable: canEdit && r.canWrite("Enable"), page: page, d: d)
                    RowDivider()
                    SettingToggleRow(title: d("m.wifi.autoChannel"), value: r.autoChannel, path: r.path("AutoChannelEnable"),
                                     writable: canEdit && r.canWrite("AutoChannelEnable"), page: page, d: d)
                    RowDivider()
                    if r.possibleChannels.isEmpty {
                        SettingTextRow(title: d("m.wifi.channel"), value: r.channel, path: r.path("Channel"),
                                       writable: canEdit && r.canWrite("Channel") && r.autoChannel != true, page: page, d: d,
                                       width: 100, check: { Int($0) == nil ? d("m.number") : nil })
                    } else {
                        SettingPickerRow(title: d("m.wifi.channel"), value: r.channel, options: r.possibleChannels,
                                         path: r.path("Channel"), writable: canEdit && r.canWrite("Channel") && r.autoChannel != true,
                                         page: page, d: d)
                    }
                    RowDivider()
                    SettingPickerRow(title: d("m.wifi.width"), value: r.bandwidth, options: r.bandwidthOptions,
                                     path: r.path("OperatingChannelBandwidth"),
                                     writable: canEdit && r.canWrite("OperatingChannelBandwidth"), page: page, d: d)
                    RowDivider()
                    SettingPickerRow(title: d("m.wifi.standards"), value: r.standards, options: r.supportedStandards,
                                     path: r.path("OperatingStandards"), writable: canEdit && r.canWrite("OperatingStandards"),
                                     page: page, d: d)
                    RowDivider()
                    SettingPickerRow(title: d("m.wifi.power"), value: r.transmitPower, options: r.transmitPowerOptions,
                                     label: { "\($0) %" }, path: r.path("TransmitPower"),
                                     writable: canEdit && r.canWrite("TransmitPower"), page: page, d: d)
                }
            }
            if !settings.ssids.isEmpty {
                MacSection(d("m.wifi.networks")) {
                    ForEach(Array(settings.ssids.enumerated()), id: \.element.id) { i, n in
                        if i > 0 { RowDivider() }
                        SettingTextRow(title: d("m.wifi.name"),
                                       detail: [n.status, n.stations.map { d("m.wifi.clients", ["n": "\($0)"]) }]
                                           .compactMap { $0 }.joined(separator: " · "),
                                       value: n.ssid, path: n.ssidPath, writable: canEdit && n.ssidWritable, page: page, d: d,
                                       check: { $0.isEmpty || $0.utf8.count > 32 ? d("m.wifi.nameInvalid") : nil })
                        RowDivider(inset: 28)
                        SettingToggleRow(title: d("m.wifi.enabled"), value: n.enabled, path: n.enablePath,
                                         writable: canEdit && n.enableWritable, page: page, d: d)
                        if !n.broadcastPath.isEmpty {
                            RowDivider(inset: 28)
                            SettingToggleRow(title: d("m.wifi.broadcast"), value: n.broadcast, path: n.broadcastPath,
                                             writable: canEdit && n.broadcastWritable, page: page, d: d)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Firewall

struct FirewallRulesCard: View {
    let chains: [FirewallChainControl]
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool
    @State private var chainID: Int?
    @State private var editing: FirewallRuleControl?
    @State private var adding = false
    @State private var deleting: FirewallRuleControl?

    var body: some View {
        let chain = chains.first { $0.id == chainID } ?? chains.first { $0.name.range(of: "filter/INPUT", options: .caseInsensitive) != nil } ?? chains[0]
        MacSection(d("m.fw.rules"), accessory: {
            HStack(spacing: 8) {
                Picker(d("m.fw.chain"), selection: Binding(get: { chain.id }, set: { chainID = $0 })) {
                    ForEach(chains) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
                if canEdit {
                    Button { adding = true } label: { Label(d("m.fw.add"), systemImage: "plus") }
                }
            }
        }) {
            if chain.rules.isEmpty {
                MacRow(d("m.fw.none"))
            }
            ForEach(Array(chain.rules.enumerated()), id: \.element.id) { i, rule in
                if i > 0 { RowDivider() }
                MacRow(rule.description ?? "\(d("m.fw.rule")) \(rule.index)", detail: summary(rule),
                       symbol: rule.target == "Accept" ? "checkmark.shield" : "xmark.shield",
                       tint: rule.target == "Accept" ? .direct : (rule.target == "Drop" || rule.target == "Reject" ? .danger : .devices)) {
                    if page.isWriting(rule.base) { ProgressView().controlSize(.small) }
                    if canEdit {
                        Button(d("m.edit")) { editing = rule }
                        Button(role: .destructive) { deleting = rule } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .help(d("m.delete"))
                    }
                }
            }
            InlineWriteError(page: page, key: "Device.Firewall.Chain.\(chain.id).", d: d, prefix: true)
        }
        .sheet(item: $editing) { rule in
            FirewallRuleSheet(d: d, page: page, title: d("m.fw.editTitle"), draft: FirewallRuleDraft(rule: rule), showsSourcePort: true) { draft in
                let params = FirewallRuleControl.leaves.compactMap { leaf -> WUSPParam? in
                    let next = draft.value(leaf)
                    return normalised(leaf, next) == normalised(leaf, rule.value(leaf)) ? nil : WUSPParam(rule.base + leaf, next)
                }
                guard !params.isEmpty else { return true }
                return await page.set(params, key: rule.base).accepted
            }
        }
        .sheet(isPresented: $adding) {
            FirewallRuleSheet(d: d, page: page, title: d("m.fw.addTitle", ["chain": chain.name]), draft: FirewallRuleDraft(), showsSourcePort: false) { draft in
                await page.add(objectPath: chain.addPath, params: draft.params, key: chain.addPath)
            }
        }
        .confirmationDialog(d("m.fw.deleteTitle"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { rule in
            Button(d("m.delete"), role: .destructive) {
                Task { await page.delete(paths: [rule.base], key: rule.base) }
            }
        } message: { rule in
            Text(summary(rule))
        }
    }

    private func normalised(_ leaf: String, _ value: String) -> String {
        leaf.hasSuffix("Port") ? WUSPSettings.port(value) : value.trimmingCharacters(in: .whitespaces)
    }

    private func summary(_ r: FirewallRuleControl) -> String {
        let any = d("m.fw.any")
        let src = r.source.isEmpty ? any : r.source
        let dst = r.destination.isEmpty ? any : r.destination
        let port = WUSPSettings.port(r.destinationPort)
        return "\(r.target) · \(WUSPSettings.protocolLabel(r.proto)) · \(src) → \(dst)\(port.isEmpty ? "" : ":" + port)"
    }
}

extension FirewallRuleDraft {
    init(rule: FirewallRuleControl) {
        self.init()
        target = rule.target
        proto = rule.proto
        source = rule.source
        destination = rule.destination
        destinationPort = WUSPSettings.port(rule.destinationPort)
        sourcePort = WUSPSettings.port(rule.sourcePort)
    }

    func value(_ leaf: String) -> String {
        switch leaf {
        case "Target": return target
        case "Protocol": return proto
        case "SourceIP": return source
        case "DestIP": return destination
        case "SourcePort": return sourcePort
        default: return destinationPort
        }
    }
}

struct FirewallRuleSheet: View {
    let d: DeviceStrings
    let page: DevicePageModel
    let title: String
    @State var draft: FirewallRuleDraft
    let showsSourcePort: Bool
    let save: (FirewallRuleDraft) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var failed = false

    static let targets = ["Accept", "Drop", "Reject", "Log"]
    static let protocols = ["-1", "6", "17", "1", "58"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title3.bold())
            Form {
                Picker(d("m.fw.action"), selection: $draft.target) {
                    ForEach(Self.targets.contains(draft.target) ? Self.targets : [draft.target] + Self.targets, id: \.self) { Text($0).tag($0) }
                }
                Picker(d("m.fw.protocol"), selection: $draft.proto) {
                    ForEach(Self.protocols.contains(draft.proto) ? Self.protocols : [draft.proto] + Self.protocols, id: \.self) {
                        Text(WUSPSettings.protocolLabel($0)).tag($0)
                    }
                }
                TextField(d("m.fw.source"), text: $draft.source, prompt: Text(d("m.fw.any")))
                if showsSourcePort {
                    TextField(d("m.fw.sourcePort"), text: $draft.sourcePort, prompt: Text(d("m.fw.any")))
                }
                TextField(d("m.fw.destination"), text: $draft.destination, prompt: Text(d("m.fw.any")))
                TextField(d("m.fw.destinationPort"), text: $draft.destinationPort, prompt: Text(d("m.fw.any")))
            }
            .formStyle(.grouped)
            if failed, let error = page.writeError {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WTColor.danger)
                    Text(writeErrorText(error, d)).font(.subheadline).foregroundStyle(WTColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    WTGetHelpButton(d("common.getHelp"), style: .link)
                }
            }
            HStack {
                if saving {
                    ProgressView().controlSize(.small)
                    Text(d("m.fw.saving")).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                }
                Spacer()
                Button(d("m.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(d("m.save")) {
                    saving = true
                    failed = false
                    Task {
                        let ok = await save(draft)
                        saving = false
                        if ok { dismiss() } else { failed = true }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving)
            }
        }
        .padding(20)
        .dsSheetFrame(width: 460)
    }
}

// MARK: - Cellular

struct CellularControlCardView: View {
    let modem: CellularControlCard
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool
    @State private var functionality: String?
    @State private var sim: String?
    @State private var imei: String?
    @State private var apnProfile: String?
    @State private var pdp: String?
    @State private var apn: String?
    @State private var smsNumber = ""
    @State private var smsText = ""
    @State private var confirmIMEI = false
    @State private var deletingSMS: SMSMessage?

    var body: some View {
        let busy = page.writing.contains { $0.hasPrefix(modem.controlBase) }
        MacSection(d("m.cell.title", ["name": modem.name])) {
            if let status = modem.lastCommandStatus {
                MacRow(d("m.cell.lastCommand"), detail: modem.lastCommandOutput) { Text(status).foregroundStyle(WTColor.textSecondary) }
                RowDivider()
            }
            if modem.supports("SetFunctionality") {
                let current = modem.functionality.isEmpty ? "Full" : modem.functionality
                applyRow(d("m.cell.mode"), changed: (functionality ?? current) != current, op: "SetFunctionality") {
                    Picker(d("m.cell.mode"), selection: Binding(get: { functionality ?? current }, set: { functionality = $0 })) {
                        Text(d("m.cell.mode.full")).tag("Full")
                        Text(d("m.cell.mode.lowPower")).tag("LowPower")
                        Text(d("m.cell.mode.disabled")).tag("Disabled")
                        Text(d("m.cell.mode.reset")).tag("Reset")
                    }
                    .labelsHidden().frame(width: 160)
                } apply: {
                    await run("SetFunctionality", [WUSPParam(modem.controlBase + "ModemFunctionality", functionality ?? current)]) { functionality = nil }
                }
                RowDivider()
            }
            if modem.supports("SwitchSIM") {
                let current = modem.simSlot.isEmpty ? "1" : modem.simSlot
                applyRow(d("m.cell.sim"), changed: (sim ?? current) != current, op: "SwitchSIM") {
                    Picker(d("m.cell.sim"), selection: Binding(get: { sim ?? current }, set: { sim = $0 })) {
                        ForEach(["1", "2", "3", "4"], id: \.self) { Text(d("m.cell.slot", ["n": $0])).tag($0) }
                    }
                    .labelsHidden().frame(width: 120)
                } apply: {
                    await run("SwitchSIM", [WUSPParam(modem.controlBase + "SIMSlot", sim ?? current)]) { sim = nil }
                }
                RowDivider()
            }
            if modem.supports("SetIMEI") {
                applyRow(d("m.cell.imei"), changed: (imei ?? modem.imeiOverride) != modem.imeiOverride, op: "SetIMEI") {
                    TextField("IMEI", text: Binding(get: { imei ?? modem.imeiOverride }, set: { imei = $0 }))
                        .textFieldStyle(.roundedBorder).font(.body.monospaced()).frame(width: 180)
                } apply: {
                    confirmIMEI = true
                }
                RowDivider()
            }
            if modem.supports("ApplyAPN") {
                let profile = modem.apnProfile.isEmpty ? "1" : modem.apnProfile
                let type = modem.apnPDPType.isEmpty ? "IPV4V6" : modem.apnPDPType
                let changed = (apnProfile ?? profile) != profile || (pdp ?? type) != type || (apn ?? modem.apn) != modem.apn
                applyRow("APN", changed: changed, op: "ApplyAPN") {
                    TextField("APN", text: Binding(get: { apn ?? modem.apn }, set: { apn = $0 }))
                        .textFieldStyle(.roundedBorder).frame(width: 150)
                    Picker(d("m.cell.pdp"), selection: Binding(get: { pdp ?? type }, set: { pdp = $0 })) {
                        Text("IPv4/v6").tag("IPV4V6"); Text("IPv4").tag("IP"); Text("IPv6").tag("IPV6")
                    }
                    .labelsHidden().frame(width: 100)
                    TextField(d("m.cell.profile"), text: Binding(get: { apnProfile ?? profile }, set: { apnProfile = $0 }))
                        .textFieldStyle(.roundedBorder).frame(width: 44)
                        .help(d("m.cell.profile"))
                } apply: {
                    await run("ApplyAPN", [WUSPParam(modem.controlBase + "APNProfileNumber", apnProfile ?? profile),
                                           WUSPParam(modem.controlBase + "APNPDPType", pdp ?? type),
                                           WUSPParam(modem.controlBase + "APN", apn ?? modem.apn)]) {
                        apnProfile = nil; pdp = nil; apn = nil
                    }
                }
                RowDivider()
            }
            ForEach(modem.controls, id: \.path) { control in
                if control.path.hasSuffix(".Enable") {
                    SettingToggleRow(title: label(control.path), value: control.value == "true" || control.value == "1",
                                     path: control.path, writable: canEdit, page: page, d: d)
                } else {
                    SettingTextRow(title: label(control.path), value: control.value, path: control.path, writable: canEdit,
                                   page: page, d: d, mono: true)
                }
                RowDivider()
            }
            if ["StartGNSS", "StopGNSS", "RefreshGNSS"].contains(where: modem.supports) {
                MacRow(d("m.cell.gnss")) {
                    ForEach(["StartGNSS", "StopGNSS", "RefreshGNSS"].filter(modem.supports), id: \.self) { op in
                        Button(d("m.cell." + op)) { Task { await run(op, []) {} } }.disabled(!canEdit || busy)
                    }
                }
                RowDivider()
            }
            if modem.supportsSMS { smsRows(busy: busy) }
            InlineWriteError(page: page, key: modem.controlBase, d: d, prefix: true)
        }
        .confirmationDialog(d("m.cell.imeiConfirm"), isPresented: $confirmIMEI) {
            Button(d("m.apply"), role: .destructive) {
                Task { await run("SetIMEI", [WUSPParam(modem.controlBase + "IMEIOverride", imei ?? modem.imeiOverride)]) { imei = nil } }
            }
        } message: {
            Text(d("m.cell.imeiConfirmBody"))
        }
        .confirmationDialog(d("m.sms.deleteTitle"), isPresented: Binding(get: { deletingSMS != nil }, set: { if !$0 { deletingSMS = nil } }),
                            presenting: deletingSMS) { m in
            Button(d("m.delete"), role: .destructive) {
                Task {
                    await run("DeleteSMS", [WUSPParam(modem.controlBase + "SMS.DeleteIndex", m.index)]) {}
                    await run("ListSMS", []) {}
                }
            }
        } message: { m in
            Text(m.body)
        }
    }

    @ViewBuilder
    private func smsRows(busy: Bool) -> some View {
        MacRow(d("m.sms.inbox"), detail: modem.sms.isEmpty ? d("m.sms.empty") : nil) {
            if modem.supports("ListSMS") {
                Button { Task { await run("ListSMS", []) {} } } label: { Label(d("m.sms.refresh"), systemImage: "arrow.clockwise") }
                    .disabled(busy)
            }
        }
        ForEach(modem.sms) { m in
            RowDivider(inset: 28)
            MacRow(m.sender, detail: m.body) {
                Text(m.timestamp).font(.caption).foregroundStyle(WTColor.textSecondary)
                if canEdit && modem.supports("DeleteSMS") && !m.index.isEmpty {
                    Button(role: .destructive) { deletingSMS = m } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .help(d("m.delete"))
                }
            }
        }
        if canEdit && modem.supports("SendSMS") {
            RowDivider()
            MacRow(d("m.sms.send")) {
                TextField(d("m.sms.number"), text: $smsNumber).textFieldStyle(.roundedBorder).frame(width: 140)
                TextField(d("m.sms.message"), text: $smsText).textFieldStyle(.roundedBorder).frame(width: 220)
                Button(d("m.sms.sendButton")) {
                    Task {
                        await run("SendSMS", [WUSPParam(modem.controlBase + "SMS.PhoneNumber", smsNumber),
                                              WUSPParam(modem.controlBase + "SMS.Message", smsText)]) {
                            smsText = ""
                        }
                        if modem.supports("ListSMS") { await run("ListSMS", []) {} }
                    }
                }
                .disabled(busy || smsNumber.trimmingCharacters(in: .whitespaces).isEmpty || smsText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    @ViewBuilder
    private func applyRow<Control: View>(_ title: String, changed: Bool, op: String, @ViewBuilder control: () -> Control,
                                         apply: @escaping () async -> Void) -> some View {
        MacRow(title) {
            if page.isWriting(modem.command(op)) { ProgressView().controlSize(.small) }
            control().disabled(!canEdit)
            if canEdit {
                Button(d("m.apply")) { Task { await apply() } }
                    .disabled(!changed || page.isWriting(modem.command(op)))
            }
        }
    }

    private func run(_ op: String, _ inputs: [WUSPParam], onSuccess: () -> Void) async {
        let reply = await page.operate(modem.command(op), inputs: inputs, key: modem.command(op))
        if reply?.outcome.accepted == true { onSuccess() }
    }

    private func label(_ path: String) -> String {
        path.replacingOccurrences(of: "Device.Cellular.", with: "")
            .replacingOccurrences(of: #"\.(\d+)\."#, with: " $1 · ", options: .regularExpression)
    }
}

// MARK: - Accounts (Device.WUSP_OSUsers)

struct AccountsCard: View {
    let users: OSUsersState
    let settings: WUSPSettings
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool
    @State private var confirm: ConfirmRequest?
    @State private var notices: [String: (String, Tone)] = [:]
    @State private var removeHome = false
    @State private var newName = ""
    @State private var newFullName = ""
    @State private var newPassword = ""
    @State private var newAdmin = false
    @State private var rebootDelay = "0"
    @State private var rebootMessage = ""

    static let prefix = "Device.WUSP_OSUsers."

    // The web's SettingsOsUsers.svelte: every action is an Operate the
    // device lists in SupportedOperations, refused here on the agent's own
    // account, a system account or the last administrator; deleting an
    // account asks for the typed word.
    private var busy: Bool { !canEdit || !users.live }

    private func run(_ key: String, _ op: String, _ inputs: [WUSPParam], ok: String) async {
        let reply = await page.operate(Self.prefix + op + "()", inputs: inputs, key: key)
        switch reply?.outcome {
        case .success: notices[key] = (ok, .good)
        case .pending: notices[key] = (d("p2.users.waiting"), .info)
        case .failed(let m): notices[key] = (writeErrorText(m, d), .bad)
        case nil: notices[key] = (writeErrorText(page.writeError ?? "", d), .bad)
        }
    }

    private func target(_ a: OSAccount) -> [WUSPParam] { [WUSPParam(Self.prefix + "Target", a.name)] }

    var body: some View {
        MacSection(d("m.users"), accessory: {
            if let status = users.status, !status.isEmpty {
                ToneLabel(text: d.or("p2.users.status." + status, status), tone: status == "ok" ? .good : (status == "disabled" ? .muted : .warn))
            }
        }) {
            if settings.osUsersEnable != nil {
                SettingToggleRow(title: d("m.users.manage"), detail: d("p2.users.manageHelp"), value: settings.osUsersEnable,
                                 path: Self.prefix + "Enable", writable: canEdit && settings.osUsersEnableWritable, page: page, d: d)
            }
            if !canEdit { Text(d("p2.users.readOnly")).font(.footnote).foregroundStyle(WTColor.textSecondary).padding(.horizontal, 14).padding(.bottom, 8) }
            let accounts = users.accounts.filter { !$0.hidden && $0.accountType != "system" && $0.accountType != "service" }
                .sorted { ($0.administrator ? 0 : 1, $0.name.lowercased()) < ($1.administrator ? 0 : 1, $1.name.lowercased()) }
            if accounts.isEmpty {
                Text(users.live ? d("p2.users.none") : d("p2.users.notCollected")).font(.subheadline).foregroundStyle(WTColor.textSecondary).padding(14)
            }
            ForEach(accounts) { a in
                RowDivider()
                MacRow(a.fullName.map { "\($0) (\(a.name))" } ?? a.name,
                       detail: [a.administrator ? d("m.users.admin") : nil, a.enabled ? nil : d("m.users.disabled"),
                                a.loggedIn ? d("m.users.signedIn") : nil].compactMap { $0 }.joined(separator: " · "),
                       symbol: a.administrator ? "person.badge.key" : "person", tint: a.enabled ? .devices : .exitOff) {
                    if page.isWriting(a.name) { ProgressView().controlSize(.small) }
                    if canEdit { menu(a) }
                }
                if let n = notices[a.name] { ActionNotice(text: n.0, tone: n.1) }
            }
            if !users.sessions.isEmpty {
                RowDivider()
                ForEach(users.sessions) { s in
                    MacRow(d("m.users.session", ["name": s.account]), detail: [s.type, s.client, s.state].compactMap { $0 }.joined(separator: " · "),
                           symbol: "display", tint: .relay) {
                        if canEdit && users.offers("LogOffSession") {
                            Button(d("m.users.logOff")) {
                                confirm = ConfirmRequest(title: d("m.users.logOffTitle", ["name": s.account]), message: d("m.users.logOffBody"),
                                                         action: d("m.users.logOff")) {
                                    await run("session:" + s.id, "LogOffSession", [WUSPParam(Self.prefix + "SessionID", s.id)], ok: d("p2.users.logoffSent"))
                                }
                            }
                            .disabled(busy)
                        }
                    }
                    if let n = notices["session:" + s.id] { ActionNotice(text: n.0, tone: n.1) }
                }
            }
            if canEdit && users.offers("CreateUser") { createForm }
            if canEdit && users.offers("Reboot") { rebootForm }
        }
        .confirmSheet($confirm, d: d)
    }

    private func menu(_ a: OSAccount) -> some View {
        let blocked = { (op: String) in users.blocked(a, op) }
        return Menu(d("m.users.actions")) {
            if !a.enabled && users.offers("EnableUser") {
                Button(d("m.users.enable")) {
                    Task { await run(a.name, "EnableUser", target(a), ok: d("p2.users.enableSent")) }
                }
                .disabled(blocked("EnableUser") != nil)
            } else if a.enabled && users.offers("DisableUser") {
                Button(d("m.users.disable")) {
                    confirm = ConfirmRequest(title: d("m.users.disableTitle", ["name": a.name]), message: d("p2.users.disableBody", ["name": a.name]),
                                             action: d("m.users.disable")) {
                        await run(a.name, "DisableUser", target(a), ok: d("p2.users.disableSent"))
                    }
                }
                .disabled(blocked("DisableUser") != nil)
            }
            if a.administrator && users.offers("RevokeAdministrator") {
                Button(d("m.users.revoke")) {
                    confirm = ConfirmRequest(title: d("m.users.revokeTitle", ["name": a.name]), message: d("p2.users.revokeBody", ["name": a.name]),
                                             action: d("m.users.revoke")) {
                        await run(a.name, "RevokeAdministrator", target(a), ok: d("p2.users.revokeSent"))
                    }
                }
                .disabled(blocked("RevokeAdministrator") != nil)
            } else if !a.administrator && users.offers("GrantAdministrator") {
                Button(d("m.users.grant")) {
                    confirm = ConfirmRequest(title: d("m.users.grantTitle", ["name": a.name]), message: d("p2.users.grantBody", ["name": a.name]),
                                             action: d("m.users.grant")) {
                        await run(a.name, "GrantAdministrator", target(a), ok: d("p2.users.grantSent"))
                    }
                }
                .disabled(blocked("GrantAdministrator") != nil)
            }
            if users.offers("DeleteUser") {
                Divider()
                Button(d("m.users.delete"), role: .destructive) { askDelete(a, home: false) }.disabled(blocked("DeleteUser") != nil)
                Button(d("m.users.deleteHome"), role: .destructive) { askDelete(a, home: true) }.disabled(blocked("DeleteUser") != nil)
            }
            if let why = ["DeleteUser", "DisableUser", "GrantAdministrator"].lazy.compactMap(blocked).first {
                Divider()
                Text(d("p2.users.blocked." + why))
            }
        }
        .fixedSize()
        .disabled(busy)
    }

    private func askDelete(_ a: OSAccount, home: Bool) {
        confirm = ConfirmRequest(title: d(home ? "m.users.deleteHomeTitle" : "m.users.deleteTitle", ["name": a.name]),
                                 message: d("p2.users.deleteBody"), action: d("m.users.delete"), typed: OSUsersState.deleteWord) {
            await run(a.name, "DeleteUser", target(a) + [WUSPParam(Self.prefix + "RemoveHomeDirectory", home ? "true" : "false")],
                      ok: d("p2.users.deleteSent"))
        }
    }

    private var createForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            RowDivider()
            Text(d("p2.users.create")).font(.subheadline.weight(.semibold)).padding(.horizontal, 14).padding(.top, 6)
            Text(d("p2.users.createHelp")).font(.footnote).foregroundStyle(WTColor.textSecondary).padding(.horizontal, 14)
            VStack(alignment: .leading, spacing: 8) {
                TextField(d("p2.users.name"), text: $newName).textFieldStyle(.roundedBorder).font(.body.monospaced()).autocorrectionDisabled()
                TextField(d("p2.users.fullName"), text: $newFullName).textFieldStyle(.roundedBorder)
                SecureField(d("p2.users.password"), text: $newPassword).textFieldStyle(.roundedBorder)
                Text(d("p2.users.passwordHelp")).font(.caption).foregroundStyle(WTColor.textSecondary)
                Toggle(d("p2.users.admin"), isOn: $newAdmin)
                HStack {
                    Spacer()
                    Button {
                        askCreate()
                    } label: { Label(d("p2.users.createButton"), systemImage: "person.badge.plus") }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: 420, alignment: .leading)
            if let n = notices["create"] { ActionNotice(text: n.0, tone: n.1) }
        }
        .padding(.bottom, 8)
    }

    private func askCreate() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            notices["create"] = (d("p2.users.nameRequired"), .bad)
            return
        }
        let full = newFullName.trimmingCharacters(in: .whitespaces)
        let admin = newAdmin
        let password = newPassword
        confirm = ConfirmRequest(title: d("p2.users.createTitle", ["name": name]), message: d("p2.users.createBody") + (admin ? "\n\n" + d("p2.users.createAdmin") : ""),
                                 action: d("p2.users.createButton"), destructive: admin) {
            await run("create", "CreateUser", [WUSPParam(Self.prefix + "NewName", name), WUSPParam(Self.prefix + "NewFullName", full),
                                               WUSPParam(Self.prefix + "NewAdministrator", admin ? "true" : "false"),
                                               WUSPParam(Self.prefix + "Password", password)], ok: d("p2.users.createSent"))
            // The password never stays in the form once it is sent.
            newName = ""
            newFullName = ""
            newPassword = ""
            newAdmin = false
        }
    }

    private var rebootForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            RowDivider()
            Text(d("p2.users.reboot")).font(.subheadline.weight(.semibold)).padding(.horizontal, 14).padding(.top, 6)
            Text(d("p2.users.rebootHelp")).font(.footnote).foregroundStyle(WTColor.textSecondary).padding(.horizontal, 14)
            HStack {
                Picker(d("p2.users.rebootDelay"), selection: $rebootDelay) {
                    ForEach(["0", "60", "300", "900", "3600"], id: \.self) { v in Text(d("p2.users.delay." + v)).tag(v) }
                }
                .frame(maxWidth: 220)
                TextField(d("p2.users.rebootMessage"), text: $rebootMessage).textFieldStyle(.roundedBorder)
                Button(d("p2.users.rebootButton")) {
                    let delay = rebootDelay
                    let message = rebootMessage.trimmingCharacters(in: .whitespaces)
                    confirm = ConfirmRequest(title: d("p2.users.rebootTitle"),
                                             message: users.loggedInCount > 0 ? d("p2.users.rebootBody", ["n": "\(users.loggedInCount)"]) : d("p2.users.rebootBodyEmpty"),
                                             action: d("p2.users.rebootButton")) {
                        await run("reboot", "Reboot", [WUSPParam(Self.prefix + "RebootDelay", delay), WUSPParam(Self.prefix + "RebootMessage", message)],
                                  ok: d("p2.users.rebootSent"))
                    }
                }
                .disabled(busy)
            }
            .padding(.horizontal, 14)
            if let n = notices["reboot"] { ActionNotice(text: n.0, tone: n.1) }
        }
        .padding(.bottom, 8)
    }
}

// MARK: - Reboot and factory reset

struct OperationsCard: View {
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool
    @State private var confirmReboot = false
    @State private var resetStep = 0

    var body: some View {
        MacSection(d("m.ops")) {
            MacRow(d("m.ops.reboot"), detail: d("m.ops.rebootHint"), symbol: "power", tint: .heroWarn) {
                if page.isWriting("Device.Reboot()") { ProgressView().controlSize(.small) }
                Button(d("m.ops.rebootButton")) { confirmReboot = true }.disabled(!canEdit || page.isWriting("Device.Reboot()"))
            }
            RowDivider(inset: 48)
            MacRow(d("m.ops.reset"), detail: d("m.ops.resetHint"), symbol: "arrow.counterclockwise", tint: .danger) {
                if page.isWriting("Device.FactoryReset()") { ProgressView().controlSize(.small) }
                Button(d("m.ops.resetButton"), role: .destructive) { resetStep = 1 }
                    .disabled(!canEdit || page.isWriting("Device.FactoryReset()"))
            }
            InlineWriteError(page: page, key: "Device.Reboot()", d: d)
            InlineWriteError(page: page, key: "Device.FactoryReset()", d: d)
        }
        .confirmationDialog(d("m.ops.rebootTitle"), isPresented: $confirmReboot) {
            Button(d("m.ops.rebootButton"), role: .destructive) {
                Task { await page.operate("Device.Reboot()", key: "Device.Reboot()") }
            }
        } message: { Text(d("m.ops.rebootBody")) }
        // Factory reset asks twice, as the web (warning, then final confirmation).
        .confirmationDialog(d("m.ops.resetTitle"), isPresented: Binding(get: { resetStep == 1 }, set: { if !$0 && resetStep == 1 { resetStep = 0 } })) {
            Button(d("m.continue"), role: .destructive) {
                DispatchQueue.main.async { resetStep = 2 }
            }
        } message: { Text(d("m.ops.resetBody")) }
        .confirmationDialog(d("m.ops.resetFinalTitle"), isPresented: Binding(get: { resetStep == 2 }, set: { if !$0 { resetStep = 0 } })) {
            Button(d("m.ops.resetButton"), role: .destructive) {
                Task { await page.operate("Device.FactoryReset()", key: "Device.FactoryReset()") }
            }
        } message: { Text(d("m.ops.resetFinalBody")) }
    }
}
