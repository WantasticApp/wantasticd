import SwiftUI
import UniformTypeIdentifiers
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// The ONU side of the Fiber tab (web: WuspOnuTab.svelte) and its settings
// cards (SettingsOnu*.svelte): the drop's optics and identity, then the
// router behind it. Writes ask first where the web asks; factory restore
// needs the typed word.

struct ONUFiberView: View {
    let onu: ONUOverview
    let page: DevicePageModel
    let d: DeviceStrings

    var body: some View {
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(d("p2.onu.title")).font(.title3.weight(.semibold))
                    Spacer()
                    ToneLabel(text: onu.linkUp == true ? d("p2.onu.linkUp") : (onu.linkUp == false ? d("p2.onu.linkDown") : d.or("p2.olt.status." + (onu.status.isEmpty ? "unknown" : onu.status), onu.status)),
                              tone: onu.linkUp == true ? .good : (onu.linkUp == false ? .bad : .muted))
                }
                let grade = OLTOptics.grade(onu.rxDbm)
                HStack(alignment: .top, spacing: 24) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(d("p2.olt.rx")).font(.caption).foregroundStyle(WTColor.textSecondary)
                        Text(OLTOptics.dbm(onu.rxDbm)).font(.title3.weight(.semibold).monospacedDigit())
                        if onu.rxDbm != nil {
                            UsageBar(fraction: OLTOptics.scale(onu.rxDbm), tint: ToneLabel.color(OLTOptics.tone(grade))).frame(width: 140)
                            Text(d("p2.optics." + grade.rawValue)).font(.caption).foregroundStyle(ToneLabel.color(OLTOptics.tone(grade)))
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(d("p2.olt.tx")).font(.caption).foregroundStyle(WTColor.textSecondary)
                        Text(OLTOptics.dbm(onu.txDbm)).font(.title3.weight(.semibold).monospacedDigit())
                    }
                    if !onu.activation.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(d("p2.onu.activation")).font(.caption).foregroundStyle(WTColor.textSecondary)
                            Text(onu.activation).font(.body.weight(.medium))
                        }
                    }
                }
                if onu.rogue { Label(d("p2.onu.rogue"), systemImage: "exclamationmark.octagon.fill").foregroundStyle(WTColor.danger) }
                if onu.los == true { Label(d("p2.onu.los"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(WTColor.danger) }
            }
            .wtCard(radius: 16)
            let optics: [(String, String)] = [(d("p2.olt.temp"), fmt(onu.temperatureC, "°C")), (d("p2.olt.voltage"), fmt(onu.voltage, "V", digits: 2)),
                                              (d("p2.olt.bias"), fmt(onu.biasMa, "mA", digits: 1)), (d("p2.onu.mode"), onu.mode),
                                              (d("p2.onu.oltType"), onu.oltType)].filter { !$0.1.isEmpty && $0.1 != "—" }
            if !onu.identity.isEmpty || !optics.isEmpty {
                MacSection(d("p2.onu.identity")) {
                    ForEach(onu.identity, id: \.0) { ValueRow(label: d.or("p2.onu.f." + $0.0, $0.0), value: $0.1, mono: true) }
                    ForEach(optics, id: \.0) { ValueRow(label: $0.0, value: $0.1) }
                }
            }
            if !onu.pon.isEmpty {
                MacSection(d("p2.onu.pon")) {
                    ForEach(onu.pon, id: \.0) { ValueRow(label: d.or("p2.onu.f." + $0.0, $0.0), value: $0.1, mono: true) }
                }
            }
            if !onu.interfaces.isEmpty || !onu.wan.isEmpty {
                MacSection(d("p2.onu.ports")) {
                    ForEach(onu.interfaces) { i in
                        MacRow(i.name + (i.lanPort.map { " · LAN \($0)" } ?? ""),
                               detail: [i.role, i.ipv4, i.mac, i.operState].filter { !$0.isEmpty }.joined(separator: " · "),
                               symbol: "cable.connector", tint: i.up == true ? .direct : .exitOff) {
                            if let up = i.up { ToneLabel(text: up ? d("p2.up") : d("p2.down"), tone: up ? .good : .muted) }
                        }
                    }
                    ForEach(onu.wan) { w in
                        MacRow(w.name.isEmpty ? "WAN \(w.index)" : w.name,
                               detail: [w.mode, w.vlanID.isEmpty ? "" : "VLAN \(w.vlanID)", w.services, w.ip, w.status].filter { !$0.isEmpty }.joined(separator: " · "),
                               symbol: "globe", tint: w.active == true ? .direct : .exitOff)
                    }
                }
            }
            if !onu.radios.isEmpty || !onu.ssids.isEmpty {
                MacSection(d("p2.onu.wifi")) {
                    ForEach(onu.radios) { r in
                        MacRow(r.band.isEmpty ? "Radio \(r.index)" : r.band,
                               detail: [r.channel.map { "\(d("p2.onu.channel")) \($0)" } ?? "", r.bandwidth, r.mode, r.country].filter { !$0.isEmpty }.joined(separator: " · "),
                               symbol: "wifi", tint: r.enabled == false ? .exitOff : .devices) {
                            if let on = r.enabled { ToneLabel(text: on ? d("common.on") : d("common.off"), tone: on ? .good : .muted) }
                        }
                        ForEach(onu.ssids(of: r)) { s in
                            ValueRow(label: s.name.isEmpty ? "SSID \(s.index)" : s.name,
                                     value: [s.authMode, s.stations.map { d("p2.onu.clients", ["n": "\($0)"]) } ?? "", s.enabled == false ? d("common.off") : ""]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        }
                    }
                    ForEach(onu.stations) { s in
                        ValueRow(label: s.mac, value: [s.band, s.signal, s.txBitrate].filter { !$0.isEmpty }.joined(separator: " · "), mono: true)
                    }
                }
            }
            if !onu.routes.isEmpty {
                MacSection(d("p2.onu.routes")) {
                    ForEach(onu.routes) { r in
                        ValueRow(label: r.destination + (r.mask.isEmpty ? "" : "/\(r.mask)"),
                                 value: [r.gateway, r.iface].filter { !$0.isEmpty }.joined(separator: " · "), mono: true)
                    }
                }
            }
            if !onu.leases.isEmpty || onu.dhcpEnabled != nil || !onu.dnsServers.isEmpty {
                MacSection(d("p2.onu.dhcpDns")) {
                    if let on = onu.dhcpEnabled { ValueRow(label: d("p2.onu.dhcp"), value: on ? d("common.on") : d("common.off")) }
                    ForEach(onu.dnsServers, id: \.index) { ValueRow(label: d("p2.onu.dns", ["n": "\($0.index)"]), value: $0.address.isEmpty ? "—" : $0.address, mono: true) }
                    ForEach(onu.leases) { l in
                        ValueRow(label: l.hostname.isEmpty ? l.mac : l.hostname, value: [l.ip, l.mac].filter { !$0.isEmpty }.joined(separator: " · "), mono: true)
                    }
                }
            }
            if !onu.firewall.isEmpty {
                MacSection(d("p2.onu.firewall", ["n": "\(onu.firewall.count)"])) {
                    ForEach(onu.firewall.prefix(100)) { f in
                        ValueRow(label: [f.table, f.chain].filter { !$0.isEmpty }.joined(separator: " / "), value: f.raw.isEmpty ? f.policy : f.raw, mono: true)
                    }
                }
            }
        }
    }
}

// MARK: - ONU settings cards

struct ONUSettingsCards: View {
    let onu: ONUOverview
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool
    @State private var confirm: ConfirmRequest?
    @State private var notices: [String: (String, Tone)] = [:]
    @State private var backup: BackupText?
    @State private var importing = false
    @State private var radioDrafts: [Int: ONUWrites.RadioDraft] = [:]
    @State private var dnsDraft: [Int: String] = [:]
    @State private var routeDest = ""
    @State private var routeGateway = ""
    @State private var routeIface = ""
    @State private var wanDraft: [Int: (vlanMode: String?, vlanID: String?, mode: String?)] = [:]

    struct BackupText: Identifiable {
        let id = UUID()
        let name: String
        let text: String
    }

    private var editable: Bool { canEdit && onu.live }

    private func run(_ key: String, _ command: String, _ inputs: [WUSPParam] = []) async {
        notices[key] = operateNotice(await page.operate(command, inputs: inputs, key: "onu-" + key), page: page, d: d)
    }

    private func set(_ key: String, _ params: [WUSPParam]) async -> Bool {
        let o = await page.set(params, key: "onu-" + key)
        notices[key] = o.isFailure ? (writeErrorText(o.message ?? "", d), .bad) : (d(o == .pending ? "m.notice.pending" : "m.notice.saved"), o == .pending ? .info : .good)
        return !o.isFailure
    }

    @ViewBuilder
    private func notice(_ key: String) -> some View {
        if let n = notices[key] { ActionNotice(text: n.0, tone: n.1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            systemCard
            if !onu.radios.isEmpty { wifiCard }
            if !onu.interfaces.isEmpty || !onu.wan.isEmpty { portsCard }
            if onu.hasNetwork { routesCard }
            if onu.dhcpEnabled != nil || !onu.dnsServers.isEmpty { dhcpCard }
            if !onu.firewall.isEmpty { firewallCard }
        }
        .confirmSheet($confirm, d: d)
        .sheet(item: $backup) { b in
            VStack(alignment: .leading, spacing: 12) {
                Text(b.name).font(.headline)
                ScrollView { Text(b.text).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(minHeight: 200)
                HStack {
                    Button(d("p2.copy")) { copyToPasteboard(b.text) }
                    ShareLink(item: b.text) { Label(d("p2.share"), systemImage: "square.and.arrow.up") }
                    Spacer()
                    Button(d("m.dismiss")) { backup = nil }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .dsSheetFrame(minWidth: 420, minHeight: 320)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .data, .json]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), data.count <= 1_000_000, let text = String(data: data, encoding: .utf8) else {
                notices["restore"] = (d("p2.onu.cfg.badFile"), .bad)
                return
            }
            confirm = ConfirmRequest(title: d("p2.onu.cfg.restoreTitle"), message: d("p2.onu.cfg.restoreBody", ["file": url.lastPathComponent]),
                                     action: d("p2.onu.cfg.restore")) {
                await run("restore", ONUWrites.restoreConfig, [WUSPParam(ONUWrites.configPath, text)])
            }
        }
    }

    private var systemCard: some View {
        MacSection(d("p2.onu.settings")) {
            if onu.values[ONUOverview.prefix + "Enable"] != nil {
                SettingToggleRow(title: d("p2.onu.manage"), detail: d("p2.onu.manageHint"), value: onu.enabled,
                                 path: ONUOverview.prefix + "Enable", writable: canEdit, page: page, d: d)
            }
            if editable {
                let cols = [GridItem(.adaptive(minimum: 170), alignment: .leading)]
                LazyVGrid(columns: cols, alignment: .leading, spacing: 8) {
                    if onu.offers("BackupConfig") {
                        Button { Task { await backupConfig(ONUWrites.backupConfig, ONUWrites.configPath, name: d("p2.onu.cfg.backup")) } } label: {
                            Label(d("p2.onu.cfg.backup"), systemImage: "square.and.arrow.down")
                        }
                    }
                    if onu.offers("Network.BackupNetworkConfig") && onu.hasNetwork {
                        Button { Task { await backupConfig(ONUWrites.backupNetworkConfig, ONUWrites.networkConfigPath, name: d("p2.onu.cfg.network")) } } label: {
                            Label(d("p2.onu.cfg.network"), systemImage: "square.and.arrow.down.on.square")
                        }
                    }
                    if onu.offers("RestoreConfig") {
                        Button { importing = true } label: { Label(d("p2.onu.cfg.restore"), systemImage: "square.and.arrow.up") }
                    }
                    if onu.offers("Reboot") {
                        Button {
                            confirm = ConfirmRequest(title: d("p2.onu.reboot.title"), message: d("p2.onu.reboot.body"), action: d("m.ops.rebootButton")) {
                                await run("reboot", ONUWrites.reboot)
                            }
                        } label: { Label(d("m.ops.rebootButton"), systemImage: "power") }
                    }
                    if onu.offers("FactoryRestore") {
                        Button(role: .destructive) {
                            confirm = ConfirmRequest(title: d("p2.onu.factory.title"), message: d("p2.onu.factory.body"),
                                                     action: d("p2.onu.factory"), typed: ONUWrites.typedWord) {
                                await run("factory", ONUWrites.factoryRestore)
                            }
                        } label: { Label(d("p2.onu.factory"), systemImage: "arrow.counterclockwise") }
                    }
                }
                .padding(14)
            }
            ForEach(["backup", "restore", "reboot", "factory"], id: \.self) { notice($0) }
        }
    }

    private func backupConfig(_ command: String, _ path: String, name: String) async {
        let reply = await page.operate(command, key: "onu-backup")
        if let text = reply?.outputs.first(where: { $0.path == path })?.value, !text.isEmpty {
            backup = BackupText(name: name, text: text)
            notices["backup"] = nil
        } else {
            notices["backup"] = reply?.outcome.succeeded == true ? (d("p2.onu.cfg.empty"), .bad) : operateNotice(reply, page: page, d: d)
        }
    }

    // Wi-Fi

    private var wifiCard: some View {
        MacSection(d("p2.onu.wifi")) {
            ForEach(onu.radios) { r in
                let draft = radioDrafts[r.index] ?? ONUWrites.RadioDraft()
                let ssids = onu.ssids(of: r)
                VStack(alignment: .leading, spacing: 0) {
                    MacRow(r.band.isEmpty ? "Radio \(r.index)" : r.band, symbol: "wifi") {
                        if editable && r.can("Enable") {
                            Toggle(d("p2.onu.radioOn"), isOn: Binding(get: { draft.enabled ?? r.enabled ?? false },
                                                                         set: { radioDrafts[r.index, default: .init()].enabled = $0 }))
                                .labelsHidden().toggleStyle(.switch)
                        }
                    }
                    if editable && r.can("Channel") {
                        MacRow(d("p2.onu.channel")) {
                            Picker(d("p2.onu.channel"), selection: Binding(get: { draft.channel ?? r.channel.map(String.init) ?? "0" },
                                                                          set: { radioDrafts[r.index, default: .init()].channel = $0 })) {
                                Text(d("p2.onu.auto")).tag("0")
                                ForEach(r.channelsAvailable, id: \.self) { Text("\($0)").tag(String($0)) }
                            }
                            .labelsHidden().frame(maxWidth: 160)
                        }
                    }
                    if editable && r.can("Bandwidth") && !r.bandwidthsAvailable.isEmpty {
                        MacRow(d("p2.onu.width")) {
                            Picker(d("p2.onu.width"), selection: Binding(get: { draft.bandwidth ?? r.bandwidth },
                                                                        set: { radioDrafts[r.index, default: .init()].bandwidth = $0 })) {
                                ForEach(r.bandwidthsAvailable, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden().frame(maxWidth: 160)
                        }
                    }
                    if editable && r.can("Mode") && !r.modesAvailable.isEmpty {
                        MacRow(d("p2.onu.wifiMode")) {
                            Picker(d("p2.onu.wifiMode"), selection: Binding(get: { draft.mode ?? r.mode },
                                                                           set: { radioDrafts[r.index, default: .init()].mode = $0 })) {
                                ForEach(r.modesAvailable, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden().frame(maxWidth: 160)
                        }
                    }
                    ForEach(ssids) { s in ssidRows(r, s, draft.ssids[s.index] ?? ONUWrites.SSIDDraft()) }
                    let change = ONUWrites.wifi(r, ssids, draft)
                    if editable && !change.inputs.isEmpty {
                        HStack {
                            if let p = change.problem { Text(d("p2.onu.problem." + p)).font(.caption).foregroundStyle(WTColor.danger) }
                            Spacer()
                            Button(d("p2.olt.ctl.discard")) { radioDrafts[r.index] = nil }
                            Button(d("m.save")) {
                                confirm = ConfirmRequest(title: d("p2.onu.wifi.saveTitle", ["band": r.band]), message: d("p2.onu.wifi.saveBody"),
                                                         action: d("m.save"), lines: change.inputs.map { "\($0.path.replacingOccurrences(of: ONUOverview.network, with: "")) = \($0.path.hasSuffix("Passphrase") ? "••••••" : $0.value)" }) {
                                    if r.legacy {
                                        if await set("radio-\(r.index)", change.inputs) { radioDrafts[r.index] = nil }
                                    } else {
                                        await run("radio-\(r.index)", ONUWrites.wifiApply, change.inputs)
                                        if notices["radio-\(r.index)"]?.1 != .bad { radioDrafts[r.index] = nil }
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(change.problem != nil)
                        }
                        .padding(14)
                    }
                    notice("radio-\(r.index)")
                    RowDivider()
                }
            }
            if editable {
                HStack {
                    if onu.offers("Network.WLAN.Restart") {
                        Button(d("p2.onu.wifi.restart")) {
                            confirm = ConfirmRequest(title: d("p2.onu.wifi.restartTitle"), message: d("p2.onu.wifi.restartBody"), action: d("p2.onu.wifi.restart")) {
                                await run("wifi-restart", ONUWrites.wifiRestart)
                            }
                        }
                    }
                    Spacer()
                }
                .padding(14)
                notice("wifi-restart")
            }
            if editable && onu.offers("Network.WLAN.KickStation") {
                ForEach(onu.stations) { s in
                    MacRow(s.mac, detail: [s.band, s.signal].filter { !$0.isEmpty }.joined(separator: " · ")) {
                        Button(d("p2.onu.kick")) {
                            confirm = ConfirmRequest(title: d("p2.onu.kickTitle", ["mac": s.mac]), message: d("p2.onu.kickBody"), action: d("p2.onu.kick")) {
                                await run("kick-\(s.index)", ONUWrites.kickStation, ONUWrites.kick(s))
                            }
                        }
                    }
                    notice("kick-\(s.index)")
                }
            }
        }
    }

    @ViewBuilder
    private func ssidRows(_ r: ONURadio, _ s: ONUSSID, _ draft: ONUWrites.SSIDDraft) -> some View {
        let bind = { (kp: WritableKeyPath<ONUWrites.SSIDDraft, String?>, fallback: String) in
            Binding<String>(get: { draft[keyPath: kp] ?? fallback }, set: { var x = radioDrafts[r.index, default: .init()].ssids[s.index] ?? .init(); x[keyPath: kp] = $0; radioDrafts[r.index, default: .init()].ssids[s.index] = x })
        }
        VStack(alignment: .leading, spacing: 0) {
            MacRow(s.name.isEmpty ? "SSID \(s.index)" : s.name, detail: s.authMode, symbol: "wifi.circle") {
                if editable && r.ssidCan("Enable") {
                    Toggle(s.name, isOn: Binding(get: { draft.enabled ?? s.enabled ?? false }, set: {
                        var x = radioDrafts[r.index, default: .init()].ssids[s.index] ?? .init(); x.enabled = $0; radioDrafts[r.index, default: .init()].ssids[s.index] = x
                    })).labelsHidden().toggleStyle(.switch)
                }
            }
            if editable && r.ssidCan("Name") {
                MacRow(d("p2.onu.ssidName")) { TextField(d("p2.onu.ssidName"), text: bind(\.name, s.name)).textFieldStyle(.roundedBorder).frame(maxWidth: 220) }
            }
            if editable && r.ssidCan("Passphrase") && s.authMode.uppercased() != "OPEN" {
                MacRow(d("p2.onu.passphrase")) { SecureField(d("p2.onu.passphraseHint"), text: bind(\.passphrase, "")).textFieldStyle(.roundedBorder).frame(maxWidth: 220) }
            }
            if editable && r.ssidCan("Hidden") {
                MacRow(d("p2.onu.hidden")) {
                    Toggle(d("p2.onu.hidden"), isOn: Binding(get: { draft.hidden ?? s.hidden ?? false }, set: {
                        var x = radioDrafts[r.index, default: .init()].ssids[s.index] ?? .init(); x.hidden = $0; radioDrafts[r.index, default: .init()].ssids[s.index] = x
                    })).labelsHidden().toggleStyle(.switch)
                }
            }
            if editable && r.ssidCan("MaxStations") {
                MacRow(d("p2.onu.maxClients")) { TextField("32", text: bind(\.maxStations, s.maxStations.map(String.init) ?? "")).textFieldStyle(.roundedBorder).frame(maxWidth: 80) }
            }
        }
        .padding(.leading, 18)
    }

    // Ports

    private var portsCard: some View {
        MacSection(d("p2.onu.ports")) {
            ForEach(onu.interfaces.filter { $0.controllable == true || $0.enabled != nil }) { i in
                MacRow(i.name + (i.lanPort.map { " · LAN \($0)" } ?? ""), detail: i.role) {
                    if editable && i.controllable != false {
                        Toggle(i.name, isOn: Binding(get: { i.enabled ?? i.up ?? false }, set: { on in
                            confirm = ConfirmRequest(title: d(on ? "p2.onu.portOnTitle" : "p2.onu.portOffTitle", ["port": i.name]),
                                                     message: d("p2.onu.portBody"), action: d("m.apply"), destructive: !on) {
                                _ = await set("if-\(i.index)", ONUWrites.interfaceEnable(i, on))
                            }
                        })).labelsHidden().toggleStyle(.switch)
                    }
                }
                notice("if-\(i.index)")
            }
            ForEach(onu.wan) { w in
                let draft = wanDraft[w.index] ?? (nil, nil, nil)
                VStack(alignment: .leading, spacing: 0) {
                    MacRow(w.name.isEmpty ? "WAN \(w.index)" : w.name, detail: [w.ip, w.status].filter { !$0.isEmpty }.joined(separator: " · "), symbol: "globe")
                    if editable {
                        MacRow(d("p2.onu.vlanMode")) {
                            TextField(d("p2.onu.vlanMode"), text: Binding(get: { draft.vlanMode ?? w.vlanMode }, set: { wanDraft[w.index, default: (nil, nil, nil)].vlanMode = $0 }))
                                .textFieldStyle(.roundedBorder).frame(maxWidth: 160)
                        }
                        MacRow("VLAN") {
                            TextField("VLAN", text: Binding(get: { draft.vlanID ?? w.vlanID }, set: { wanDraft[w.index, default: (nil, nil, nil)].vlanID = $0 }))
                                .textFieldStyle(.roundedBorder).frame(maxWidth: 100)
                        }
                        let changes = ONUWrites.wan(w, vlanMode: draft.vlanMode, vlanID: draft.vlanID, mode: draft.mode)
                        if !changes.isEmpty {
                            HStack {
                                Spacer()
                                Button(d("m.save")) {
                                    confirm = ConfirmRequest(title: d("p2.onu.wanTitle"), message: d("p2.onu.wanBody"), action: d("m.save"),
                                                             lines: changes.map { "\($0.path.split(separator: ".").last ?? ""): \($0.value)" }) {
                                        if await set("wan-\(w.index)", changes) { wanDraft[w.index] = nil }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .padding(14)
                        }
                    }
                    notice("wan-\(w.index)")
                }
            }
        }
    }

    // Routes

    private var routesCard: some View {
        MacSection(d("p2.onu.routes")) {
            ForEach(onu.routes) { r in
                MacRow(r.destination + (r.mask.isEmpty ? "" : "/\(r.mask)"), detail: [r.gateway, r.iface].filter { !$0.isEmpty }.joined(separator: " · ")) {
                    if editable && !r.isDefault && onu.offers("Network.Route.Delete") {
                        Button(role: .destructive) {
                            confirm = ConfirmRequest(title: d("p2.onu.routeDeleteTitle", ["route": r.destination]), message: d("p2.onu.routeDeleteBody"),
                                                     action: d("m.delete")) {
                                await run("route", ONUWrites.routeDelete, ONUWrites.routeDeleteInputs(r))
                            }
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(d("m.delete"))
                    }
                }
            }
            if editable && onu.offers("Network.Route.Add") {
                HStack {
                    TextField(d("p2.onu.routeDest"), text: $routeDest).textFieldStyle(.roundedBorder)
                    TextField(d("p2.onu.routeGateway"), text: $routeGateway).textFieldStyle(.roundedBorder)
                    TextField(d("p2.onu.routeIface"), text: $routeIface).textFieldStyle(.roundedBorder).frame(maxWidth: 110)
                    Button(d("m.add")) {
                        let inputs = ONUWrites.routeAddInputs(destination: routeDest, gateway: routeGateway, iface: routeIface)
                        confirm = ConfirmRequest(title: d("p2.onu.routeAddTitle"), message: d("p2.onu.routeAddBody"), action: d("m.add"), destructive: false,
                                                 lines: inputs.map { "\($0.path.split(separator: ".").last ?? ""): \($0.value)" }) {
                            await run("route", ONUWrites.routeAdd, inputs)
                            if notices["route"]?.1 != .bad { routeDest = ""; routeGateway = ""; routeIface = "" }
                        }
                    }
                    .disabled(routeDest.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .font(.body.monospaced())
                .padding(14)
            }
            notice("route")
        }
    }

    // DHCP and DNS

    private var dhcpCard: some View {
        MacSection(d("p2.onu.dhcpDns")) {
            if let on = onu.dhcpEnabled {
                MacRow(d("p2.onu.dhcp")) {
                    if editable {
                        Toggle(d("p2.onu.dhcp"), isOn: Binding(get: { on }, set: { next in
                            if next {
                                Task { _ = await set("dhcp", ONUWrites.dhcp(true)) }
                            } else {
                                confirm = ConfirmRequest(title: d("p2.onu.dhcpOffTitle"), message: d("p2.onu.dhcpOffBody"), action: d("p2.turnOff")) {
                                    _ = await set("dhcp", ONUWrites.dhcp(false))
                                }
                            }
                        })).labelsHidden().toggleStyle(.switch)
                    } else {
                        Text(on ? d("common.on") : d("common.off")).foregroundStyle(WTColor.textSecondary)
                    }
                    if editable && onu.offers("Network.DHCP.Restart") {
                        Button(d("p2.restart")) { Task { await run("dhcp", ONUWrites.dhcpRestart) } }
                    }
                }
                notice("dhcp")
            }
            ForEach(onu.dnsServers, id: \.index) { s in
                MacRow(d("p2.onu.dns", ["n": "\(s.index)"])) {
                    if editable {
                        TextField("1.1.1.1", text: Binding(get: { dnsDraft[s.index] ?? s.address }, set: { dnsDraft[s.index] = $0 }))
                            .textFieldStyle(.roundedBorder).font(.body.monospaced()).frame(maxWidth: 200)
                    } else {
                        Text(s.address).font(.body.monospaced()).foregroundStyle(WTColor.textSecondary)
                    }
                }
            }
            if editable && !dnsDraft.isEmpty {
                HStack {
                    Spacer()
                    Button(d("m.save")) {
                        let params = dnsDraft.keys.sorted().map { ONUWrites.dnsServer($0, dnsDraft[$0] ?? "") }
                        guard params.allSatisfy({ WUSPSettings.isIPAddress($0.value) }) else {
                            notices["dns"] = (d("m.dns.invalid", ["value": params.first { !WUSPSettings.isIPAddress($0.value) }?.value ?? ""]), .bad)
                            return
                        }
                        Task { if await set("dns", params) { dnsDraft = [:] } }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(14)
            }
            if editable && onu.offers("Network.DNS.Restart") {
                HStack { Spacer(); Button(d("p2.restartDns")) { Task { await run("dns", ONUWrites.dnsRestart) } } }.padding(14)
            }
            notice("dns")
        }
    }

    // Firewall

    private var firewallCard: some View {
        let chains = Array(Set(onu.firewall.map { "\($0.table)/\($0.chain)" })).sorted()
        return MacSection(d("p2.onu.firewall", ["n": "\(onu.firewall.count)"])) {
            ForEach(onu.firewall.prefix(150)) { f in
                MacRow([f.table, f.chain].filter { !$0.isEmpty }.joined(separator: " / "), detail: f.raw.isEmpty ? f.policy : f.raw) {
                    if editable, let inputs = ONUWrites.firewallDeleteInputs(f), onu.offers("Network.Firewall.DeleteRule") {
                        Button(role: .destructive) {
                            confirm = ConfirmRequest(title: d("p2.onu.fwDeleteTitle"), message: "\(f.table.isEmpty ? "filter" : f.table): \(f.raw)",
                                                     action: d("m.delete"), typed: "DELETE") {
                                await run("fw", ONUWrites.firewallDelete, inputs)
                            }
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(d("m.delete"))
                    }
                }
            }
            if editable && onu.offers("Network.Firewall.FlushChain") {
                Menu(d("p2.onu.fwFlush")) {
                    ForEach(chains, id: \.self) { c in
                        Button(c, role: .destructive) {
                            let parts = c.split(separator: "/", maxSplits: 1).map(String.init)
                            confirm = ConfirmRequest(title: d("p2.onu.fwFlushTitle", ["chain": c]), message: d("p2.onu.fwFlushBody"),
                                                     action: d("p2.onu.fwFlush"), typed: "FLUSH") {
                                await run("fw", ONUWrites.firewallFlush, ONUWrites.flushInputs(table: parts.first ?? "", chain: parts.last ?? ""))
                            }
                        }
                    }
                }
                .fixedSize()
                .padding(14)
            }
            notice("fw")
        }
    }
}
