#if os(macOS)
import SwiftUI
import WantasticConsole
import WantasticConsoleAPI

/// "Who can reach whom" (the web console's ReachMatrix): rows are sources,
/// columns destinations, over GetTenantAccessMatrix. Selecting a square asks
/// to switch it, then applies the same explicit pair link as the web
/// (SetTenantPairAccess) with an optimistic update that rolls back on error.
/// A device and its own connection (the hub's carve-out) can never be
/// blocked: the diagonal has no button, and before any block the hub's own
/// CheckTenantAccess is asked whether the pair is the carve-out.
/// Reads happen on open, on Refresh and after a change; never on a timer.
struct ReachMatrixCard: View {
    let model: MainWindowModel
    let settings: ACLSettings

    @State private var matrix: AccessMatrix?
    @State private var traffic = 0
    @State private var port = "443"
    @State private var shown = (protocolNumber: 0, port: 0)
    @State private var loading = false
    @State private var error: String?
    @State private var notice: (text: String, isError: Bool)?
    @State private var updated: Date?
    @State private var pending: Set<String> = []
    @State private var hover: (r: Int, c: Int)?
    @State private var cursor: (r: Int, c: Int) = (0, 1)
    @State private var proposal: Proposal?
    @FocusState private var gridFocused: Bool

    private let cell: CGFloat = 26
    private let headerHeight: CGFloat = 96
    private let rowLabelWidth: CGFloat = 150

    struct Proposal: Identifiable {
        let r: Int, c: Int
        let from: String, to: String
        let allow: Bool
        var id: String { "\(r)>\(c)" }
    }

    var body: some View {
        let m = model.mac
        MacSection(m("matrix.title"), accessory: { controls }) {
            VStack(alignment: .leading, spacing: 10) {
                if !settings.fullNetwork {
                    quiet(m("matrix.tagLimited"))
                } else if let error, matrix == nil {
                    ErrorCard(title: m("matrix.loadFailed"), message: error, retryTitle: model.deviceStrings("state.tryAgain"),
                              helpTitle: model.strings("help.get")) { Task { await load() } }
                } else if let matrix {
                    if matrix.count == 0 {
                        quiet(m("matrix.empty"))
                    } else {
                        summary(matrix)
                        if let notice {
                            if notice.isError {
                                InlineError(message: notice.text, help: model.strings("help.get"))
                            } else {
                                Label(notice.text, systemImage: "info.circle").font(.subheadline)
                                    .foregroundStyle(WTColor.textSecondary)
                            }
                        }
                        ScrollView([.horizontal, .vertical]) {
                            grid(matrix)
                                .padding(.bottom, 4)
                        }
                        .frame(maxHeight: min(CGFloat(matrix.count) * cell + headerHeight + 24, 620))
                        if matrix.truncated {
                            quiet(m("matrix.truncated", ["n": "\(matrix.count)"]))
                        }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                }
                footer
            }
            .padding(14)
        }
        .task { if matrix == nil && settings.fullNetwork { await load() } }
        .sheet(item: $proposal) { p in confirmSheet(p) }
    }

    // MARK: Pieces

    private func quiet(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(WTColor.textSecondary)
            .frame(maxWidth: .infinity, minHeight: 60)
    }

    private var controls: some View {
        let m = model.mac
        return HStack(spacing: 6) {
            Picker(m("matrix.traffic"), selection: $traffic) {
                Text(m("matrix.any")).tag(0)
                Text("TCP").tag(6)
                Text("UDP").tag(17)
                Text("ICMP").tag(1)
            }
            .labelsHidden()
            .fixedSize()
            .onChange(of: traffic) { _, t in if t == 0 || t == 1 { Task { await load() } } }
            if traffic == 6 || traffic == 17 {
                TextField(m("matrix.port"), text: $port)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 64)
                    .environment(\.layoutDirection, .leftToRight)
                    .onSubmit { Task { await load() } }
                Button(m("matrix.show")) { Task { await load() } }.disabled(loading)
            }
            Button { Task { await load() } } label: {
                if loading { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(.borderless)
            .help(m("toolbar.refresh"))
            .accessibilityLabel(m("toolbar.refresh"))
            .disabled(loading || !settings.fullNetwork)
        }
    }

    private func summary(_ matrix: AccessMatrix) -> some View {
        let m = model.mac
        let c = matrix.counts
        return HStack(spacing: 14) {
            Text(m("matrix.summary", ["allowed": "\(c.allowed)", "blocked": "\(c.blocked)"]))
                .font(.subheadline.weight(.medium))
            Spacer()
            legend(symbol: "checkmark", tint: WTTint.direct.text, text: m("matrix.legendAllowed"))
            legend(symbol: "nosign", tint: Viz.critical, text: m("matrix.legendBlocked"))
        }
    }

    private func legend(symbol: String, tint: Color, text: String) -> some View {
        Label {
            Text(text).font(.caption)
        } icon: {
            Image(systemName: symbol).font(.caption.weight(.bold)).foregroundStyle(tint)
        }
        .foregroundStyle(WTColor.textSecondary)
    }

    private var footer: some View {
        let m = model.mac
        return HStack {
            if let updated {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(context.date.timeIntervalSince(updated) < 45
                         ? m("matrix.updatedNow")
                         : m("matrix.updated", ["age": updated.formatted(.relative(presentation: .named))]))
                }
                .font(.caption).foregroundStyle(WTColor.textSecondary)
            }
            Spacer()
            Button(m("matrix.open")) { model.consoleSession().open(.access) }
                .buttonStyle(.link)
                .font(.caption)
        }
    }

    // MARK: Grid

    private func name(_ matrix: AccessMatrix, _ i: Int) -> String {
        let id = matrix.peerIDs[i]
        return model.consoleDevice(id: id)?.displayName ?? String(id.prefix(8))
    }

    private func grid(_ matrix: AccessMatrix) -> some View {
        let n = matrix.count
        return VStack(alignment: .leading, spacing: 0) {
            // Column headers, rotated, full name on hover.
            HStack(alignment: .bottom, spacing: 0) {
                Text(model.mac("matrix.fromTo"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WTColor.textSecondary)
                    .frame(width: rowLabelWidth, height: headerHeight, alignment: .bottomLeading)
                ForEach(0..<n, id: \.self) { j in
                    let label = name(matrix, j)
                    Text(label)
                        .font(.caption)
                        .lineLimit(1)
                        .frame(width: 110, alignment: .leading)
                        .rotationEffect(.degrees(-60), anchor: .leading)
                        .offset(x: cell / 2, y: -8)
                        .frame(width: cell, height: headerHeight, alignment: .bottomLeading)
                        .foregroundStyle(hover?.c == j ? Color.primary : WTColor.textSecondary)
                        .fontWeight(hover?.c == j ? .semibold : .regular)
                        .help(label)
                        .accessibilityHidden(true)
                }
            }
            ForEach(0..<n, id: \.self) { i in
                HStack(spacing: 0) {
                    let label = name(matrix, i)
                    Text(label)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .fontWeight(hover?.r == i ? .semibold : .regular)
                        .foregroundStyle(hover?.r == i ? Color.primary : WTColor.textSecondary)
                        .frame(width: rowLabelWidth, height: cell, alignment: .leading)
                        .help(label)
                        .accessibilityHidden(true)
                    ForEach(0..<n, id: \.self) { j in
                        square(matrix, i, j)
                    }
                }
            }
        }
        .focusable()
        .focused($gridFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .space]) { press in
            move(press.key, n: n, matrix: matrix)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.mac("matrix.title"))
    }

    @ViewBuilder
    private func square(_ matrix: AccessMatrix, _ i: Int, _ j: Int) -> some View {
        let highlighted = hover.map { $0.r == i || $0.c == j } ?? false
        let focused = gridFocused && cursor.r == i && cursor.c == j
        if i == j {
            Rectangle().fill(Color.clear)
                .frame(width: cell, height: cell)
                .background(highlighted ? Color.primary.opacity(0.04) : .clear)
                .accessibilityHidden(true)
        } else {
            let ok = matrix.allows(i, j)
            let busy = pending.contains("\(i)>\(j)")
            let sentence = tooltip(matrix, i, j)
            Button {
                cursor = (i, j)
                ask(matrix, i, j)
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill((ok ? WTTint.direct.text : Viz.critical).opacity(highlighted ? 0.2 : 0.12))
                    if busy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: ok ? "checkmark" : "nosign")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(ok ? WTTint.direct.text : Viz.critical)
                    }
                    if focused {
                        RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 2)
                    }
                }
                .padding(1.5)
                .frame(width: cell, height: cell)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!settings.canEdit || busy)
            .onHover { inside in
                if inside { hover = (i, j) } else if hover?.r == i && hover?.c == j { hover = nil }
            }
            .help(sentence)
            .accessibilityLabel(model.mac("matrix.axLabel", [
                "from": name(matrix, i), "to": name(matrix, j),
                "state": ok ? model.mac("matrix.stateAllowed") : model.mac("matrix.stateBlocked"),
            ]))
            .accessibilityHint(settings.canEdit ? (ok ? model.mac("matrix.clickToBlock") : model.mac("matrix.clickToAllow")) : "")
        }
    }

    private func tooltip(_ matrix: AccessMatrix, _ i: Int, _ j: Int) -> String {
        let m = model.mac
        let from = name(matrix, i), to = name(matrix, j)
        let ok = matrix.allows(i, j)
        let state = m(ok ? "matrix.allowed" : "matrix.blocked", ["from": from, "to": to])
        guard settings.canEdit else { return state }
        return state + " " + m(ok ? "matrix.clickToBlock" : "matrix.clickToAllow")
    }

    /// Arrow keys move over the squares (stepping over the diagonal); Space
    /// asks to switch the focused one.
    private func move(_ key: KeyEquivalent, n: Int, matrix: AccessMatrix) -> KeyPress.Result {
        guard n > 1 else { return .ignored }
        if key == .space {
            ask(matrix, cursor.r, cursor.c)
            return .handled
        }
        let rtl = model.isRightToLeft
        let step: (Int, Int)
        switch key {
        case .upArrow: step = (-1, 0)
        case .downArrow: step = (1, 0)
        case .leftArrow: step = (0, rtl ? 1 : -1)
        case .rightArrow: step = (0, rtl ? -1 : 1)
        default: return .ignored
        }
        var r = cursor.r + step.0, c = cursor.c + step.1
        if r == c { r += step.0; c += step.1 }
        guard r >= 0, c >= 0, r < n, c < n else { return .handled }
        cursor = (r, c)
        hover = (r, c)
        return .handled
    }

    // MARK: Changing a square

    private func ask(_ matrix: AccessMatrix, _ i: Int, _ j: Int) {
        guard settings.canEdit, i != j, i < matrix.count, j < matrix.count, !pending.contains("\(i)>\(j)") else { return }
        proposal = Proposal(r: i, c: j, from: name(matrix, i), to: name(matrix, j), allow: !matrix.allows(i, j))
    }

    private var trafficText: String {
        let m = model.mac
        switch shown.protocolNumber {
        case 6: return m("matrix.trafficPort", ["proto": "TCP", "port": "\(shown.port)"])
        case 17: return m("matrix.trafficPort", ["proto": "UDP", "port": "\(shown.port)"])
        case 1: return "ICMP"
        default: return m("matrix.anyLower")
        }
    }

    private func confirmSheet(_ p: Proposal) -> some View {
        let m = model.mac
        return VStack(alignment: .leading, spacing: 14) {
            Label(m(p.allow ? "matrix.confirmAllow" : "matrix.confirmBlock", ["from": p.from, "to": p.to]),
                  systemImage: p.allow ? "checkmark.circle" : "nosign")
                .font(.headline)
            Text(m(p.allow ? "matrix.confirmAllowBody" : "matrix.confirmBlockBody",
                   ["from": p.from, "to": p.to, "traffic": trafficText]))
                .fixedSize(horizontal: false, vertical: true)
            Text(m("matrix.oneWay", ["from": p.from, "to": p.to]))
                .font(.subheadline).foregroundStyle(WTColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(model.consoleStrings("common.cancel")) { proposal = nil }.keyboardShortcut(.cancelAction)
                Button(m(p.allow ? "matrix.allow" : "matrix.block")) {
                    proposal = nil
                    Task { await apply(p) }
                }
                .keyboardShortcut(.defaultAction)
                .tint(p.allow ? nil : Viz.critical)
            }
        }
        .padding(22)
        .frame(width: 460)
    }

    private func apply(_ p: Proposal) async {
        guard let api = model.pagesAPI, let before = matrix, p.r < before.count, p.c < before.count else { return }
        let source = before.peerIDs[p.r], dest = before.peerIDs[p.c]
        let key = "\(p.r)>\(p.c)"
        notice = nil
        // The carve-out: a device and its own connection are never blocked,
        // and a block whose check failed is refused (fails closed).
        if !p.allow {
            let check = try? await api.checkAccess(from: source, to: dest, protocolNumber: shown.protocolNumber,
                                                   port: shown.port > 0 ? "\(shown.port)" : "")
            switch PairBlockGuard.verdict(check) {
            case .allowed: break
            case .carveOut:
                notice = (model.mac("matrix.carveOut", ["from": p.from, "to": p.to]), true)
                return
            case .unchecked:
                notice = (model.mac("matrix.checkFailed"), true)
                return
            }
        }
        pending.insert(key)
        matrix = before.setting(p.r, p.c, to: p.allow)
        defer { pending.remove(key) }
        do {
            let result = try await api.setPairAccess(from: source, to: dest, allow: p.allow,
                                                     protocolNumber: shown.protocolNumber, port: shown.port)
            if let fresh = result.matrix { matrix = fresh } else { await reload(api) }
            updated = Date()
            if result.allowed != p.allow {
                notice = (model.mac("matrix.notApplied"), true)
            } else if result.addedCatchAll {
                notice = (model.mac("matrix.catchAllAdded"), false)
            }
        } catch {
            matrix = before
            notice = (model.mac("matrix.failed", ["error": ActionState.message(error)]), true)
            await reload(api)
        }
    }

    private func reload(_ api: any ConsolePagesAPI) async {
        if let fresh = try? await api.accessMatrix(protocolNumber: shown.protocolNumber, port: shown.port) {
            matrix = fresh
            updated = Date()
        }
    }

    private func load() async {
        guard let api = model.pagesAPI, settings.fullNetwork else { return }
        loading = true
        defer { loading = false }
        let next = (protocolNumber: traffic, port: traffic == 6 || traffic == 17 ? Int(port) ?? 0 : 0)
        do {
            matrix = try await api.accessMatrix(protocolNumber: next.protocolNumber, port: next.port)
            shown = next
            updated = Date()
            error = nil
        } catch {
            self.error = ActionState.message(error)
        }
    }
}
#endif
