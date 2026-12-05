import SwiftUI
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// The schema-driven OLT controls (web: WuspOltControls.svelte). Every value,
// table and command the agent's control schema describes, grouped as the
// OLT's own pages are. Values are edited as drafts and applied together
// after a review (one Set per page section); commands open a form with
// their inputs, limits and effect; destructive ones need the typed word.
// Without a schema the values are listed read-only and the agent can be
// asked for its schema once (DescribeControls).

struct OLTControlsPanel: View {
    let olt: OLTOverview
    let page: DevicePageModel
    let d: DeviceStrings
    let canEdit: Bool
    /// Limit to these parts of the model (the settings cards); nil = all.
    var prefixes: [String]?
    /// Show "Load controls" when the agent has no schema in the snapshot.
    var allowDescribe = true
    @State private var fetched: OLTControlSchema?
    @State private var drafts: [String: String] = [:]
    @State private var confirm: ConfirmRequest?
    @State private var command: CommandForm?
    @State private var notice: (String, Tone)?
    @State private var describing = false
    @State private var open: Set<String> = []
    @State private var search = ""

    struct CommandForm: Identifiable {
        let id = UUID()
        let command: OLTControlSchema.Command
        /// Fixed inputs (a table row's key), not shown as fields.
        var fixed: [WUSPParam] = []
        var title: String?
    }

    private var schema: OLTControlSchema? {
        if let fetched, olt.controlSchemaVersion.isEmpty || (fetched.version ?? "").isEmpty || fetched.version == olt.controlSchemaVersion {
            return fetched
        }
        return OLTControlSchema.inline(olt)
    }

    private var editable: Bool { canEdit && olt.live }

    @State private var groups: [OLTControlGroup]?

    /// What the groups depend on: the snapshot's revision and the schema.
    private var groupsKey: String {
        "\(page.revision)|\(schema?.version ?? "-")|\(schema?.params.count ?? 0)|\((prefixes ?? []).joined(separator: ","))"
    }

    var body: some View {
        let schema = self.schema
        let groups = self.groups ?? []
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        VStack(alignment: .leading, spacing: 12) {
            header(schema: schema)
            if let notice { ActionNotice(text: notice.0, tone: notice.1) }
            if self.groups == nil {
                ProgressView().frame(maxWidth: .infinity, minHeight: 60)
            } else if groups.isEmpty {
                Text(d("p2.olt.ctl.none")).font(.subheadline).foregroundStyle(WTColor.textSecondary)
            }
            ForEach(groups) { g in
                let sections = q.isEmpty ? g.sections : g.sections.filter { matches($0, q) }
                if !sections.isEmpty {
                    MacSection(g.name) {
                        ForEach(Array(sections.enumerated()), id: \.element.id) { i, s in
                            if i > 0 { RowDivider() }
                            sectionView(s, forceOpen: !q.isEmpty || (prefixes != nil && sections.count == 1))
                        }
                    }
                }
            }
        }
        // Grouping walks every OLT value (thousands on a big OLT): off the
        // main actor, again only when the snapshot or the schema changes.
        .task(id: groupsKey) {
            let schema = self.schema, values = olt.values, prefixes = self.prefixes
            self.groups = await Task.detached(priority: .userInitiated) {
                OLTControls.groups(schema: schema, values: values, prefixes: prefixes)
            }.value
        }
        .confirmSheet($confirm, d: d)
        .sheet(item: $command) { form in
            OLTCommandSheet(form: form, d: d, page: page, autoSave: olt.autoSave) { text, tone in
                notice = (text, tone)
                command = nil
            } cancel: { command = nil }
        }
    }

    private func matches(_ s: OLTControlSection, _ q: String) -> Bool {
        (s.group + " " + s.section + " " + s.page).lowercased().contains(q)
            || s.fields.contains { ($0.title + " " + $0.path).lowercased().contains(q) }
            || s.commands.contains { $0.title.lowercased().contains(q) }
            || s.raw.contains { $0.path.lowercased().contains(q) }
    }

    @ViewBuilder
    private func header(schema: OLTControlSchema?) -> some View {
        HStack(spacing: 10) {
            if prefixes == nil {
                TextField(d("p2.olt.ctl.search"), text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
            }
            Spacer(minLength: 0)
            if schema == nil && allowDescribe && editable && olt.offers("DescribeControls") {
                Button {
                    Task { await describe() }
                } label: {
                    Label(d("p2.olt.ctl.load"), systemImage: "list.bullet.rectangle")
                }
                .disabled(describing)
                if describing { ProgressView().controlSize(.small) }
            }
            if !drafts.isEmpty {
                Button(d("p2.olt.ctl.discard")) { drafts = [:] }
                Button {
                    review(schema: schema)
                } label: {
                    Text(d("p2.olt.ctl.review", ["n": "\(drafts.count)"]))
                }
                .buttonStyle(.borderedProminent)
            }
        }
        if schema == nil {
            Text(d("p2.olt.ctl.readOnly")).font(.footnote).foregroundStyle(WTColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if !olt.live {
            Text(d("p2.olt.notLive")).font(.footnote).foregroundStyle(WTColor.textSecondary)
        }
    }

    @ViewBuilder
    private func sectionView(_ s: OLTControlSection, forceOpen: Bool) -> some View {
        let isOpen = forceOpen || open.contains(s.id)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if open.contains(s.id) { open.remove(s.id) } else { open.insert(s.id) }
            } label: {
                HStack {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold))
                        .foregroundStyle(WTColor.textSecondary)
                    Text(s.title).font(.body.weight(.medium))
                    Spacer()
                    Text(d("p2.olt.ctl.counts", ["v": "\(s.fields.count + s.raw.count)", "c": "\(s.commands.count)"]))
                        .font(.caption).foregroundStyle(WTColor.textSecondary)
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)
            .disabled(forceOpen)
            if isOpen {
                ForEach(s.fields) { p in fieldRow(p) }
                ForEach(s.raw, id: \.path) { r in
                    ValueRow(label: r.path.replacingOccurrences(of: OLTOverview.prefix, with: ""), value: r.value.isEmpty ? "—" : r.value, mono: true)
                }
                ForEach(s.tables) { t in tableView(t) }
                if !s.commands.isEmpty {
                    commandButtons(s.commands)
                }
            }
        }
    }

    @ViewBuilder
    private func fieldRow(_ p: OLTControlSchema.Param) -> some View {
        let current = olt.values[p.path] ?? ""
        let value = drafts[p.path] ?? current
        let writable = editable && p.writable && schema != nil
        let problem = drafts[p.path].flatMap { OLTControls.problem(p, $0) }
        MacRow(p.title + (p.units.map { " (\($0))" } ?? ""), detail: problem.map { d("p2.olt.problem." + $0) } ?? p.help) {
            if p.risky {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(d("p2.olt.ctl.risky"))
                    .accessibilityLabel(d("p2.olt.ctl.risky"))
            }
            if writable {
                control(p, value: value)
            } else {
                Text(p.access == "writeOnly" ? "••••••" : (current.isEmpty ? "—" : label(p, current)))
                    .font(.callout.monospaced()).foregroundStyle(WTColor.textSecondary).textSelection(.enabled)
            }
        }
    }

    private func label(_ p: OLTControlSchema.Param, _ v: String) -> String {
        if let e = p.enum, let labels = p.enumLabels, let i = e.firstIndex(of: v), i < labels.count { return labels[i] }
        return v
    }

    @ViewBuilder
    private func control(_ p: OLTControlSchema.Param, value: String) -> some View {
        let set = { (v: String) in
            if v == (olt.values[p.path] ?? "") { drafts[p.path] = nil } else { drafts[p.path] = v }
        }
        let type = (p.type ?? "").lowercased()
        if type == "boolean" || type == "bool" {
            Toggle(p.title, isOn: Binding(get: { ["true", "1"].contains(value.lowercased()) }, set: { set($0 ? "true" : "false") }))
                .labelsHidden().toggleStyle(.switch)
        } else if let choices = p.enum, !choices.isEmpty {
            Picker(p.title, selection: Binding(get: { value }, set: { set($0) })) {
                ForEach(choices.contains(value) || value.isEmpty ? choices : [value] + choices, id: \.self) { c in
                    Text(label(p, c)).tag(c)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 220)
        } else {
            TextField(p.title, text: Binding(get: { value }, set: { set($0) }))
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .frame(maxWidth: 220)
        }
    }

    /// A table's rows, its key column first. Adding and deleting rows are
    /// the page's own commands (listed with the section), as on the web:
    /// their forms take the row keys.
    @ViewBuilder
    private func tableView(_ t: OLTControlSection.TableRows) -> some View {
        let names = t.columns.isEmpty ? Array(Set(t.rows.flatMap { $0.cells.keys })).sorted() : t.columns.map(\.name)
        let key = t.def.key.flatMap { names.contains($0) ? $0 : nil }
        let columns = Array(((key.map { [$0] } ?? []) + names.filter { $0 != key }).prefix(5))
        let titles = Dictionary(t.columns.map { ($0.name, $0.title) }, uniquingKeysWith: { a, _ in a })
        VStack(alignment: .leading, spacing: 4) {
            Text(t.def.label ?? t.def.path).font(.subheadline.weight(.semibold))
            if t.rows.isEmpty {
                Text(d("p2.none")).font(.footnote).foregroundStyle(WTColor.textSecondary)
            }
            ForEach(t.rows.prefix(50)) { r in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(r.instance)").font(.caption.monospacedDigit()).foregroundStyle(WTColor.textSecondary).frame(width: 28, alignment: .leading)
                    Text(columns.map { "\(titles[$0] ?? $0): \(r[$0] ?? "—")" }.joined(separator: " · "))
                        .font(.callout.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if t.rows.count > 50 {
                Text(d("m.ros.more", ["n": "\(t.rows.count - 50)"])).font(.footnote).foregroundStyle(WTColor.textSecondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func commandButtons(_ commands: [OLTControlSchema.Command]) -> some View {
        let columns = [GridItem(.adaptive(minimum: 150), alignment: .leading)]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            ForEach(commands) { c in
                Button(role: c.destructive ? .destructive : nil) {
                    command = CommandForm(command: c)
                } label: {
                    Label(c.title, systemImage: c.destructive ? "exclamationmark.octagon" : (c.disruptive ? "exclamationmark.triangle" : "play"))
                        .lineLimit(2)
                }
                .disabled(!editable)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func review(schema: OLTControlSchema?) {
        let params = schema?.params ?? []
        let byPath = Dictionary(params.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let problems = drafts.compactMap { path, v in byPath[path].flatMap { OLTControls.problem($0, v) } }
        guard problems.isEmpty else {
            notice = (d("p2.olt.ctl.fix"), .bad)
            return
        }
        let risky = drafts.keys.contains { byPath[$0]?.risky == true }
        let lines = drafts.keys.sorted().map { path -> String in
            let title = byPath[path]?.title ?? path
            return "\(title): \(olt.values[path] ?? "—") → \(drafts[path] ?? "")"
        }
        let changes = drafts
        confirm = ConfirmRequest(title: d("p2.olt.ctl.reviewTitle"), message: risky ? d("p2.olt.ctl.reviewRisky") : d("p2.olt.ctl.reviewBody"),
                                 action: d("p2.olt.ctl.apply", ["n": "\(changes.count)"]), destructive: risky, lines: lines) {
            await apply(changes, params: byPath)
        }
    }

    /// One Set per page section, in order; stops at the first refusal.
    private func apply(_ changes: [String: String], params: [String: OLTControlSchema.Param]) async {
        var bySection: [String: [WUSPParam]] = [:]
        var order: [String] = []
        for path in changes.keys.sorted() {
            let p = params[path]
            let key = [p?.group ?? "", p?.section ?? "", p?.page ?? ""].joined(separator: "/")
            if bySection[key] == nil { order.append(key) }
            bySection[key, default: []].append(WUSPParam(path, changes[path]!.trimmingCharacters(in: .whitespaces)))
        }
        for key in order {
            let list = bySection[key]!
            let outcome = await page.set(list, key: "olt-ctl")
            if outcome.isFailure {
                notice = (writeErrorText(outcome.message ?? "", d), .bad)
                return
            }
            for p in list { drafts[p.path] = nil }
        }
        notice = (olt.autoSave == false ? d("p2.olt.unsaved") : d("m.notice.saved"), olt.autoSave == false ? .warn : .good)
    }

    private func describe() async {
        describing = true
        defer { describing = false }
        let reply = await page.operate(OLTOverview.prefix + "DescribeControls()", key: "olt-describe")
        let raw = reply?.outputs.first { $0.path == OLTOverview.prefix + "ControlSchema" }?.value
        if let parsed = OLTControlSchema.parse(raw) {
            fetched = parsed
            notice = nil
        } else {
            notice = reply?.outcome.succeeded == true ? (d("p2.olt.ctl.badSchema"), .bad) : operateNotice(reply, page: page, d: d)
        }
    }
}

/// A command's form: its inputs with their limits, its effect, the typed
/// word for destructive ones, then the result and any outputs.
struct OLTCommandSheet: View {
    let form: OLTControlsPanel.CommandForm
    let d: DeviceStrings
    let page: DevicePageModel
    let autoSave: Bool?
    let done: (String, Tone) -> Void
    let cancel: () -> Void
    @State private var values: [String: String] = [:]
    @State private var word = ""
    @State private var running = false
    @State private var output: String?

    var body: some View {
        let c = form.command
        let args = (c.inputs ?? []).filter { a in !form.fixed.contains { $0.path.hasSuffix("." + a.name) } }
        let problems = args.compactMap { a in OLTControls.problem(a, values[a.name] ?? "").map { (a.name, $0) } }
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(form.title ?? c.title).font(.headline)
                if let help = c.help, !help.isEmpty { Text(help).font(.subheadline).foregroundStyle(WTColor.textSecondary) }
                if c.effect == "disruptive" { Label(d("p2.olt.ctl.disruptive"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                if c.destructive { Label(d("p2.olt.ctl.destructive"), systemImage: "exclamationmark.octagon").foregroundStyle(WTColor.danger) }
                ForEach(args) { a in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(a.name + (a.required == true ? " *" : "")).font(.subheadline.weight(.medium))
                        if let choices = a.enum, !choices.isEmpty {
                            Picker(a.name, selection: Binding(get: { values[a.name] ?? "" }, set: { values[a.name] = $0 })) {
                                Text("—").tag("")
                                ForEach(Array(choices.enumerated()), id: \.offset) { i, v in
                                    Text(a.enumLabels.flatMap { i < $0.count ? $0[i] : nil } ?? v).tag(v)
                                }
                            }
                            .labelsHidden()
                        } else {
                            TextField(a.help ?? a.name, text: Binding(get: { values[a.name] ?? "" }, set: { values[a.name] = $0 }))
                                .textFieldStyle(.roundedBorder)
                                .font(.body.monospaced())
                                .autocorrectionDisabled()
                        }
                        if let p = problems.first(where: { $0.0 == a.name }), !(values[a.name] ?? "").isEmpty || a.required == true {
                            Text(d("p2.olt.problem." + p.1)).font(.caption).foregroundStyle(WTColor.danger)
                        }
                    }
                }
                if c.destructive {
                    Text(d("p2.typeToConfirm", ["word": OLTControls.typedWord])).font(.subheadline)
                    TextField(OLTControls.typedWord, text: $word).textFieldStyle(.roundedBorder).font(.body.monospaced())
                        .autocorrectionDisabled()
                }
                if let output {
                    Text(output).font(.callout.monospaced()).textSelection(.enabled)
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(WTColor.hairline.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                }
                HStack {
                    Spacer()
                    Button(output == nil ? d("m.cancel") : d("m.dismiss")) { output == nil ? cancel() : done(d("m.notice.done"), .good) }
                        .keyboardShortcut(.cancelAction)
                    if output == nil {
                        Button(d("p2.run")) { Task { await run(args) } }
                            .buttonStyle(.borderedProminent)
                            .tint(c.disruptive ? WTColor.danger : .accentColor)
                            .disabled(running || !problems.isEmpty || (c.destructive && word.trimmingCharacters(in: .whitespaces) != OLTControls.typedWord))
                        if running { ProgressView().controlSize(.small) }
                    }
                }
            }
            .padding(20)
        }
        .dsSheetFrame(minWidth: 360, minHeight: 220)
    }

    private func run(_ args: [OLTControlSchema.Arg]) async {
        running = true
        defer { running = false }
        let c = form.command
        let inputs = form.fixed + OLTControls.inputs(c.with(inputs: args), values)
        let reply = await page.operate(c.path, inputs: inputs, key: c.path)
        let outputs = (c.outputs ?? []).compactMap { a in reply?.outputs.first { $0.path == a.path }?.value }.filter { !$0.isEmpty }
        let (text, tone) = operateNotice(reply, page: page, d: d)
        if !outputs.isEmpty, reply?.outcome.succeeded == true {
            output = outputs.joined(separator: "\n")
        } else if reply?.outcome.succeeded == true, c.effect != "none", autoSave == false {
            done(d("p2.olt.unsaved"), .warn)
        } else {
            done(text, tone)
        }
    }
}
