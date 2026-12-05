import SwiftUI
import UniformTypeIdentifiers
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// The OLT's settings cards (web: SettingsOlt.svelte, SettingsOltOnboarding,
// -Ports, -Vlans, -Protection, -Management). The system card keeps the
// web's own controls (collection switch, automatic save, save, backup,
// restore, restart, factory restore); the other five are the schema-driven
// controls scoped to their part of the OLT model, so each value, table and
// command keeps its limits, effect and confirmation.

struct OLTSettingsCards: View {
    let olt: OLTOverview
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool
    @State private var confirm: ConfirmRequest?
    @State private var notices: [String: (String, Tone)] = [:]
    @State private var backup: String?
    @State private var importing = false

    /// The cards the OLT reports anything for (computed off the main actor).
    @State private var present: Set<OLTSettingsCard> = []

    private var editable: Bool { canEdit && olt.live }
    private var schema: OLTControlSchema? { OLTControlSchema.inline(olt) }

    var body: some View {
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            systemCard
            ForEach(OLTSettingsCard.allCases.filter { $0 != .system && present.contains($0) }) { card in
                VStack(alignment: .leading, spacing: 6) {
                    Label(d("p2.oltcard." + card.rawValue), systemImage: card.symbol).font(.headline)
                    Text(d("p2.oltcard." + card.rawValue + ".hint")).font(.footnote).foregroundStyle(WTColor.textSecondary)
                    OLTControlsPanel(olt: olt, page: page, d: d, canEdit: canEdit, prefixes: card.prefixes, allowDescribe: false)
                }
            }
        }
        .task(id: page.revision) {
            let values = olt.values, schema = self.schema
            present = await Task.detached(priority: .userInitiated) {
                Set(OLTSettingsCard.allCases.filter { card in
                    let p = card == .system ? [OLTOverview.prefix + "System."] : card.prefixes.map { OLTOverview.prefix + $0 }
                    return values.keys.contains { k in p.contains { k.hasPrefix($0) } }
                        || (schema?.operations.contains { op in p.contains { op.path.hasPrefix($0) } } ?? false)
                })
            }.value
        }
        .confirmSheet($confirm, d: d)
        .sheet(isPresented: Binding(get: { backup != nil }, set: { if !$0 { backup = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text(d("p2.olt.backupTitle")).font(.headline)
                ScrollView { Text(backup ?? "").font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(minHeight: 220)
                HStack {
                    Button(d("p2.copy")) { copyToPasteboard(backup ?? "") }
                    ShareLink(item: backup ?? "") { Label(d("p2.share"), systemImage: "square.and.arrow.up") }
                    Spacer()
                    Button(d("m.dismiss")) { backup = nil }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .dsSheetFrame(minWidth: 440, minHeight: 320)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .data]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), data.count <= 1_000_000, let text = String(data: data, encoding: .utf8) else {
                notices["restore"] = (d("p2.onu.cfg.badFile"), .bad)
                return
            }
            confirm = ConfirmRequest(title: d("p2.olt.restoreTitle"), message: d("p2.onu.cfg.restoreBody", ["file": url.lastPathComponent]),
                                     action: d("p2.onu.cfg.restore")) {
                await run("restore", "RestoreConfig", [WUSPParam(OLTOverview.prefix + "Config", text)])
            }
        }
    }

    private func run(_ key: String, _ op: String, _ inputs: [WUSPParam] = []) async {
        notices[key] = operateNotice(await page.operate(OLTOverview.prefix + op + "()", inputs: inputs, key: "olt-" + key), page: page, d: d)
    }

    private var systemCard: some View {
        MacSection(d("p2.oltcard.system")) {
            if olt.value("Enable") != nil {
                SettingToggleRow(title: d("p2.olt.collect"), detail: d("p2.olt.collectHint"), value: olt.enabled,
                                 path: OLTOverview.prefix + "Enable", writable: canEdit,
                                 page: page, d: d)
            }
            if let auto = olt.autoSave {
                SettingToggleRow(title: d("p2.olt.autoSave"), detail: d("p2.olt.autoSaveHint"), value: auto,
                                 path: OLTOverview.prefix + "AutoSave", writable: editable, page: page, d: d)
            }
            if editable {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading, spacing: 8) {
                    if olt.offers("SaveConfig", schema: schema) {
                        Button { confirm = ConfirmRequest(title: d("p2.olt.saveTitle"), message: d("p2.olt.saveBody"), action: d("p2.olt.save"), destructive: false) {
                            await run("save", "SaveConfig") } } label: { Label(d("p2.olt.save"), systemImage: "externaldrive.badge.checkmark") }
                    }
                    if olt.offers("BackupConfig", schema: schema) {
                        Button {
                            Task {
                                let reply = await page.operate(OLTOverview.prefix + "BackupConfig()", key: "olt-backup")
                                if let text = reply?.outputs.first(where: { $0.path == OLTOverview.prefix + "Config" })?.value, !text.isEmpty {
                                    backup = text
                                } else {
                                    notices["backup"] = reply?.outcome.succeeded == true ? (d("p2.onu.cfg.empty"), .bad) : operateNotice(reply, page: page, d: d)
                                }
                            }
                        } label: { Label(d("p2.onu.cfg.backup"), systemImage: "square.and.arrow.down") }
                    }
                    if olt.offers("RestoreConfig", schema: schema) {
                        Button { importing = true } label: { Label(d("p2.onu.cfg.restore"), systemImage: "square.and.arrow.up") }
                    }
                    if olt.offers("Reboot", schema: schema) {
                        Button { confirm = ConfirmRequest(title: d("p2.olt.rebootTitle"), message: d("p2.olt.rebootBody"), action: d("m.ops.rebootButton")) {
                            await run("reboot", "Reboot") } } label: { Label(d("m.ops.rebootButton"), systemImage: "power") }
                    }
                    if olt.offers("FactoryRestore", schema: schema) {
                        Button(role: .destructive) {
                            confirm = ConfirmRequest(title: d("p2.olt.factoryTitle"), message: d("p2.olt.factoryBody"), action: d("p2.onu.factory"),
                                                     typed: "RESTORE") { await run("factory", "FactoryRestore") }
                        } label: { Label(d("p2.onu.factory"), systemImage: "arrow.counterclockwise") }
                    }
                }
                .padding(14)
            } else if !olt.live {
                Text(d("p2.olt.notLive")).font(.footnote).foregroundStyle(WTColor.textSecondary).padding(14)
            }
            ForEach(["save", "backup", "restore", "reboot", "factory"], id: \.self) { k in
                if let n = notices[k] { ActionNotice(text: n.0, tone: n.1) }
            }
            if present.contains(.system) {
                RowDivider()
                OLTControlsPanel(olt: olt, page: page, d: d, canEdit: canEdit, prefixes: ["System."], allowDescribe: false)
                    .padding(14)
            }
        }
    }
}
