import SwiftUI
import UniformTypeIdentifiers
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// The data model, backups and RouterOS API tabs (DEVICE_PARITY.md).

// MARK: - Data model

public struct DataModelTab: View {
    let d: DeviceStrings
    let page: DevicePageModel
    @State private var search = ""
    @State private var filter: DataModelBrowser.Filter = .all
    @State private var expanded: Set<String> = []
    @State private var sorted: [String]?
    @State private var merged: (paths: [String], objects: Set<String>, model: [String: String])?

    public init(d: DeviceStrings, page: DevicePageModel) {
        self.d = d
        self.page = page
    }

    private func filterPicker(_ totals: DataModelBrowser.Totals) -> some View {
        Picker(d("m.dm.filter"), selection: $filter) {
            Text(d("m.dm.all", ["n": "\(totals.all)"])).tag(DataModelBrowser.Filter.all)
            Text(d("p2.dm.live", ["n": "\(totals.live)"])).tag(DataModelBrowser.Filter.live)
            Text(d("m.dm.writable", ["n": "\(totals.writable)"])).tag(DataModelBrowser.Filter.writable)
            Text(d("m.dm.readOnly", ["n": "\(totals.readOnly)"])).tag(DataModelBrowser.Filter.readOnly)
            if totals.objects > 0 {
                Text(d("p2.dm.objects", ["n": "\(totals.objects)"])).tag(DataModelBrowser.Filter.objects)
            }
        }
        .labelsHidden()
    }

    public var body: some View {
        let snapshot = page.snapshot
        let totals = DataModelBrowser.totals(snapshot, supported: page.supportedDM)
        let result = DataModelBrowser.browse(snapshot, paths: merged?.paths ?? sorted, search: search, filter: filter,
                                             objects: merged?.objects ?? [], model: merged?.model ?? [:])
        let groups = result.groups
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    TextField(d("m.dm.search"), text: $search)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 200, maxWidth: 320)
                    filterPicker(totals).pickerStyle(.segmented).fixedSize()
                    Spacer()
                    if page.loadingSupportedDM { ProgressView().controlSize(.small) }
                }
                VStack(alignment: .leading, spacing: 8) {
                    TextField(d("m.dm.search"), text: $search).textFieldStyle(.roundedBorder)
                    HStack {
                        filterPicker(totals).pickerStyle(.menu)
                        Spacer()
                        if page.loadingSupportedDM { ProgressView().controlSize(.small) }
                    }
                }
            }
            Text(d("m.dm.note")).font(.footnote).foregroundStyle(WTColor.textSecondary)
            if result.truncated {
                Label(d("m.dm.truncated"), systemImage: "line.3.horizontal.decrease.circle")
                    .font(.footnote).foregroundStyle(WTTint.heroWarn.text)
            }
            if groups.isEmpty {
                ContentUnavailableView(d("m.dm.none"), systemImage: "magnifyingglass").frame(minHeight: 160)
            }
            ForEach(groups) { g in
                let open = !search.isEmpty || expanded.contains(g.name)
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        if expanded.contains(g.name) { expanded.remove(g.name) } else { expanded.insert(g.name) }
                    } label: {
                        HStack {
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(open ? 90 : 0))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(WTColor.textSecondary)
                            Text(g.name).font(.body.weight(.semibold))
                            Spacer()
                            Text("\(g.rows.count)").monospacedDigit().foregroundStyle(WTColor.textSecondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if open {
                        ForEach(g.rows.prefix(400)) { row in
                            RowDivider()
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(row.leaf)
                                    .font(.callout.monospaced())
                                    .frame(minWidth: 120, idealWidth: 220, alignment: .leading)
                                    .textSelection(.enabled)
                                    .help(row.path)
                                Text(row.isObject ? d("p2.dm.object") : (row.value.isEmpty ? (row.isLive ? "—" : d("p2.dm.notReported")) : row.value))
                                    .font(.callout.monospaced())
                                    .foregroundStyle(WTColor.textSecondary)
                                    .textSelection(.enabled)
                                    .lineLimit(4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if row.writable {
                                    Text(d("m.dm.writableBadge"))
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Capsule().fill(WTTint.exit.text.opacity(0.12)))
                                        .foregroundStyle(WTTint.exit.text)
                                }
                            }
                            .environment(\.layoutDirection, .leftToRight)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .contextMenu {
                                Button(d("m.dm.copyPath")) { copyToPasteboard(row.path) }
                                Button(d("m.dm.copyValue")) { copyToPasteboard(row.value) }
                            }
                        }
                        if g.rows.count > 400 {
                            RowDivider()
                            Text(d("m.dm.more", ["n": "\(g.rows.count - 400)"]))
                                .font(.footnote).foregroundStyle(WTColor.textSecondary)
                                .padding(10)
                        }
                    }
                }
                .wtCard(radius: DSScale.cardRadius, padding: 0)
            }
        }
        // The supported data model once (objects, values not reported),
        // as the web's Data model tab reads it.
        .task { await page.loadSupportedDM() }
        // Sort the paths once per snapshot, off the main actor.
        .task(id: snapshot.count &+ page.supportedDM.count) {
            let s = snapshot
            let entries = page.supportedDM
            sorted = await Task.detached(priority: .userInitiated) { DataModelBrowser.sortedPaths(s) }.value
            merged = entries.isEmpty ? nil : await Task.detached(priority: .userInitiated) { DataModelBrowser.mergedPaths(s, supported: entries) }.value
        }
    }
}

// MARK: - Backups

@MainActor
@Observable
final class BackupsModel {
    var rows: [DeviceBackup] = []
    var loading = false
    var working: String?
    var error: String?
    var notice: String?
    let api: any DeviceAPI
    let device: Peer

    init(api: any DeviceAPI, device: Peer) {
        self.api = api
        self.device = device
    }

    func load() async {
        loading = true
        defer { loading = false }
        do {
            rows = try await api.listBackups(peerID: device.id, publicKey: device.publicKey, name: device.displayName)
            error = nil
        } catch {
            self.error = DevicePageModelMessage.text(error)
        }
    }

    func run(_ key: String, notice: String, _ op: @escaping @MainActor () async throws -> Void) async {
        working = key
        defer { working = nil }
        do {
            try await op()
            error = nil
            self.notice = notice
            await load()
        } catch {
            self.error = DevicePageModelMessage.text(error)
        }
    }
}

/// Console errors as the device pages word them.
enum DevicePageModelMessage {
    static func text(_ error: Error) -> String {
        switch error {
        case ConsoleError.refused(let text): return text
        case ConsoleError.timedOut: return "timeout"
        case ConsoleError.connectionLost, ConsoleError.notReady: return "offline"
        default: return error.localizedDescription
        }
    }
}

public struct BackupsTab: View {
    let d: DeviceStrings
    let device: Peer
    let page: DevicePageModel
    @State private var backups: BackupsModel?
    @State private var name = ""
    @State private var applying: DeviceBackup?
    @State private var deleting: DeviceBackup?
    @State private var downloading: String?
    @State private var downloadError: String?
    @State private var file: DownloadedFile?

    public init(d: DeviceStrings, device: Peer, page: DevicePageModel) {
        self.d = d
        self.device = device
        self.page = page
    }

    /// One fresh single-use ticket per click, then the file (the web's
    /// `download`), saved where the user chooses.
    private func download(_ b: DeviceBackup, _ artifact: SnapshotArtifact) async {
        guard let client = page.deviceAPI.downloads, downloading == nil else { return }
        downloading = b.id + ":" + artifact.rawValue
        defer { downloading = nil }
        do {
            let got = try await client.download(id: b.id, artifact: artifact, peerID: device.id.isEmpty ? device.publicKey : device.id,
                                                name: b.name.isEmpty ? device.displayName : b.name)
            downloadError = nil
            file = DownloadedFile(data: got.data, filename: got.filename)
        } catch {
            downloadError = DevicePageModelMessage.text(error)
        }
    }

    @ViewBuilder
    private func downloadButtons(_ b: DeviceBackup) -> some View {
        if page.deviceAPI.downloads != nil {
            if b.hasExport {
                Button { Task { await download(b, .export) } } label: {
                    Label(d("p2.bk.export", ["size": d.bytes(Int64(b.exportSize))]),
                          systemImage: "arrow.down.doc")
                }
                .disabled(downloading != nil)
            }
            if b.hasBinaryBackup && b.binaryBackupSize > 0 {
                Button { Task { await download(b, .binary) } } label: {
                    Label(d("p2.bk.binary", ["size": d.bytes(Int64(b.binaryBackupSize))]),
                          systemImage: "arrow.down.circle")
                }
                .disabled(downloading != nil)
            }
            if downloading?.hasPrefix(b.id + ":") == true { ProgressView().controlSize(.small) }
        }
    }

    public var body: some View {
        let canEdit = device.viewerCanWrite
        // The web's gates: WUSP snapshots can be taken only from a device
        // with WUSP data; RouterOS backups arrive from the router's scheduler.
        let supportsWUSP = (page.data?.fieldCount ?? 0) > 0 && !page.isStale(peer: device)
        let supportsRouterOS = DeviceTabCatalog.isRouterOS(device)
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            Text(d(supportsWUSP && supportsRouterOS ? "m.bk.about" : (supportsRouterOS ? "m.bk.aboutRouterOS" : "m.bk.aboutWUSP")))
                .font(.subheadline).foregroundStyle(WTColor.textSecondary)
            if let backups {
                if let error = backups.error {
                    ErrorCard(title: d("m.bk.failed"), message: message(error), retryTitle: d("state.tryAgain"),
                              helpTitle: d("common.getHelp")) { Task { await backups.load() } }
                } else if let notice = backups.notice {
                    Label(d("m.bk.notice." + notice), systemImage: "checkmark.circle.fill")
                        .font(.subheadline).foregroundStyle(WTTint.direct.text)
                }
                if canEdit && supportsWUSP {
                    MacSection(d("m.bk.create")) {
                        MacRow(d("m.bk.name"), detail: d("m.bk.createHint")) {
                            TextField(device.displayName, text: $name).textFieldStyle(.roundedBorder).frame(minWidth: 120, maxWidth: 240)
                            Button(d("m.bk.createButton")) {
                                let label = name.trimmingCharacters(in: .whitespaces).isEmpty ? device.displayName : name
                                Task {
                                    await backups.run("create", notice: "created") {
                                        _ = try await backups.api.createBackup(peerID: device.id, name: label)
                                    }
                                    name = ""
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(backups.working != nil)
                        }
                    }
                }
                MacSection(d("m.bk.list")) {
                    if backups.rows.isEmpty {
                        MacRow(backups.loading ? d("m.loading") : d("m.bk.none"))
                    }
                    ForEach(Array(backups.rows.enumerated()), id: \.element.id) { i, b in
                        if i > 0 { RowDivider(inset: 48) }
                        MacRow(b.name.isEmpty ? d("m.bk.untitled") : b.name, detail: detail(b, d), symbol: "clock.arrow.circlepath", tint: .relay) {
                            if backups.working == b.id { ProgressView().controlSize(.small) }
                            downloadButtons(b)
                            if canEdit {
                                if b.canRestore {
                                    Button(d("m.bk.apply")) { applying = b }.disabled(backups.working != nil)
                                }
                                Button(role: .destructive) { deleting = b } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless)
                                    .help(d("m.delete"))
                                    .disabled(backups.working != nil)
                            }
                        }
                    }
                }
                if supportsRouterOS {
                    Text(d("m.bk.routerosNote")).font(.footnote).foregroundStyle(WTColor.textSecondary)
                }
                if let downloadError {
                    ErrorCard(title: d("p2.bk.downloadFailed"), message: message(downloadError), retryTitle: d("m.dismiss"),
                              helpTitle: d("common.getHelp")) { self.downloadError = nil }
                }
                if page.deviceAPI.downloads == nil, backups.rows.contains(where: { $0.hasExport || $0.hasBinaryBackup }) {
                    Text(d("m.bk.downloadNote")).font(.footnote).foregroundStyle(WTColor.textSecondary)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .fileExporter(isPresented: Binding(get: { file != nil }, set: { if !$0 { file = nil } }), document: file,
                      contentType: .data, defaultFilename: file?.filename) { _ in file = nil }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticRefresh)) { _ in
            Task { await backups?.load() }
        }
        .task(id: device.id) {
            let m = BackupsModel(api: page.deviceAPI, device: device)
            backups = m
            await m.load()
        }
        .confirmationDialog(d("m.bk.applyTitle"), isPresented: Binding(get: { applying != nil }, set: { if !$0 { applying = nil } }),
                            presenting: applying) { b in
            Button(d("m.bk.apply"), role: .destructive) {
                guard let backups else { return }
                Task { await backups.run(b.id, notice: "applied") { try await backups.api.applyBackup(peerID: device.id, snapshotID: b.id) } }
            }
        } message: { b in
            Text(d("m.bk.applyBody", ["name": b.name, "device": device.displayName]))
        }
        .confirmationDialog(d("m.bk.deleteTitle"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { b in
            Button(d("m.delete"), role: .destructive) {
                guard let backups else { return }
                Task { await backups.run(b.id, notice: "deleted") { try await backups.api.deleteBackup(id: b.id) } }
            }
        } message: { b in
            Text(b.name)
        }
    }

    private func message(_ e: String) -> String {
        return e == "timeout" ? d("m.error.timeout") : (e == "offline" ? d("m.error.offline") : e)
    }

    private func detail(_ b: DeviceBackup, _ d: DeviceStrings) -> String {
        var parts: [String] = []
        if let date = b.createdAt { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if b.fieldCount > 0 { parts.append(d("m.bk.fields", ["n": "\(b.fieldCount)"])) }
        if b.hasExport { parts.append(d("m.bk.export", ["size": d.bytes(Int64(b.exportSize))])) }
        if b.hasBinaryBackup { parts.append(d("m.bk.binary", ["size": d.bytes(Int64(b.binaryBackupSize))])) }
        if !b.softwareVersion.isEmpty { parts.append(b.softwareVersion) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - RouterOS API

public struct RouterOSTab: View {
    let d: DeviceStrings
    let device: Peer
    let page: DevicePageModel
    @State private var ros: RouterOSWorkspaceModel?
    @State private var selection: RouterOSRecord.ID?
    @State private var editor: EditorState?
    @State private var deleting: RouterOSRecord?
    @State private var showAccess = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    struct EditorState: Identifiable {
        let id = UUID()
        let record: RouterOSRecord?
    }

    public init(d: DeviceStrings, device: Peer, page: DevicePageModel) {
        self.d = d
        self.device = device
        self.page = page
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DSScale.sectionGap) {
            if let ros {
                header(ros, d)
                if let error = ros.error {
                    ErrorCard(title: d("m.ros.problem"), message: message(error), retryTitle: d("state.tryAgain"),
                              helpTitle: d("common.getHelp")) { Task { await ros.refresh() } }
                } else if let notice = ros.notice {
                    Label(d("m.ros.notice." + noticeKey(notice)), systemImage: "checkmark.circle.fill")
                        .font(.subheadline).foregroundStyle(WTTint.direct.text)
                }
                if !ros.accessReady || showAccess {
                    RouterOSAccessCard(ros: ros, d: d, canEdit: device.viewerCanWrite) { showAccess = false }
                }
                workspace(ros, d)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .task(id: device.id) {
            let m = RouterOSWorkspaceModel(peerID: device.id.isEmpty ? device.publicKey : device.id, api: page.deviceAPI)
            ros = m
            await m.open()
        }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticRefresh)) { _ in
            Task { await ros?.refresh() }
        }
        .sheet(item: $editor) { state in
            if let ros {
                RouterOSEditorSheet(d: d, resource: d("m.ros.resource." + ros.selected.key), record: state.record,
                                    failure: { ros.error.map(message) }) { fields in
                    if let record = state.record { return await ros.update(id: record.id, fields: fields) }
                    return await ros.add(fields)
                }
            }
        }
        .confirmationDialog(d("m.ros.deleteTitle"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { r in
            Button(d("m.delete"), role: .destructive) {
                Task {
                    if await ros?.delete(id: r.id) == true, selection == r.id { selection = nil }
                }
            }
        } message: { r in
            Text(d("m.ros.deleteBody", ["id": r.id, "resource": d("m.ros.resource." + (ros?.selected.key ?? ""))]))
        }
    }

    @ViewBuilder
    private func header(_ ros: RouterOSWorkspaceModel, _ d: DeviceStrings) -> some View {
        let o = ros.overview
        let r = o?.systemResource ?? [:]
        HStack(alignment: .top, spacing: 14) {
            WTIconCircle("cylinder.split.1x2", tint: ros.accessReady ? .direct : .heroWarn, size: DSScale.cardIcon)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(o?.identity.identity ?? device.displayName).font(.headline)
                    Label(ros.accessReady ? d("m.ros.ready") : d("m.ros.accessRequired"),
                          systemImage: ros.accessReady ? "checkmark.seal.fill" : "key")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ros.accessReady ? WTTint.direct.text : WTTint.heroWarn.text)
                }
                let facts = [o?.identity.boardName ?? o?.identity.model, o?.identity.version.map { "RouterOS \($0)" },
                             o?.identity.architecture, r["uptime"].map { d("m.ros.uptime", ["v": $0]) },
                             r["cpu-load"].map { d("m.ros.cpu", ["v": $0]) },
                             ros.accessReady ? o?.capability.apiPort.map { "API \($0)\(o?.capability.apiTLS == true ? " · TLS" : "")" } : nil]
                    .compactMap { $0 }
                if !facts.isEmpty {
                    Text(facts.joined(separator: " · ")).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                }
            }
            Spacer()
            if ros.loadingOverview { ProgressView().controlSize(.small) }
            if ros.accessReady && device.viewerCanWrite {
                Button(d("m.ros.changeLogin")) { showAccess.toggle() }
            }
        }
        .wtCard(radius: DSScale.cardRadius)
    }

    /// A phone: the resource rail becomes a menu and the table keeps three
    /// columns.
    private var compact: Bool {
        #if os(iOS)
        return sizeClass == .compact
        #else
        return false
        #endif
    }

    @ViewBuilder
    private func workspace(_ ros: RouterOSWorkspaceModel, _ d: DeviceStrings) -> some View {
        if compact {
            VStack(alignment: .leading, spacing: 10) {
                Picker(d("m.ros.resource." + ros.selected.key), selection: Binding(get: { ros.selected }, set: { r in
                    selection = nil
                    Task { await ros.choose(r) }
                })) {
                    ForEach(RouterOSResource.menuOrder) { r in
                        Label(d("m.ros.resource." + r.key) + (ros.count(r).map { " (\($0))" } ?? ""), systemImage: r.symbol).tag(r)
                    }
                }
                .pickerStyle(.menu)
                resourceDetail(ros, d)
            }
        } else {
            wideWorkspace(ros, d)
        }
    }

    @ViewBuilder
    private func wideWorkspace(_ ros: RouterOSWorkspaceModel, _ d: DeviceStrings) -> some View {
        HStack(alignment: .top, spacing: 14) {
            // Resource list (the web's left rail).
            VStack(alignment: .leading, spacing: 0) {
                ForEach(RouterOSResource.menuOrder) { r in
                    Button {
                        selection = nil
                        Task { await ros.choose(r) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: r.symbol).frame(width: 18)
                            Text(d("m.ros.resource." + r.key))
                            Spacer(minLength: 4)
                            if ros.loading.contains(r) {
                                ProgressView().controlSize(.mini)
                            } else if let n = ros.count(r) {
                                Text("\(n)").monospacedDigit().foregroundStyle(WTColor.textSecondary)
                            }
                        }
                        .font(.callout)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(ros.selected == r ? Color.accentColor.opacity(0.15) : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
            .frame(width: 200)
            .wtCard(radius: DSScale.cardRadius, padding: 0)

            resourceDetail(ros, d)
        }
    }

    @ViewBuilder
    private func resourceDetail(_ ros: RouterOSWorkspaceModel, _ d: DeviceStrings) -> some View {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text(d("m.ros.resource." + ros.selected.key)).font(.title3.weight(.semibold))
                    if let t = ros.tables[ros.selected], t.cached {
                        Text(d("m.ros.cached")).font(.caption).foregroundStyle(WTColor.textSecondary)
                    }
                    Spacer()
                    TextField(d("m.ros.search"), text: Binding(get: { ros.search }, set: { ros.search = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 90, maxWidth: 200)
                        .disabled(!ros.accessReady)
                    Button { Task { await ros.load(ros.selected) } } label: { Image(systemName: "arrow.clockwise") }
                        .help(d("header.refresh"))
                        .disabled(!ros.accessReady || ros.loading.contains(ros.selected))
                    if device.viewerCanWrite {
                        Button { editor = EditorState(record: nil) } label: { Label(d("m.add"), systemImage: "plus") }
                            .disabled(!ros.accessReady || ros.working)
                    }
                }
                if let err = ros.tableErrors[ros.selected] {
                    ErrorCard(title: d("m.ros.loadFailed"), message: message(err), retryTitle: d("state.tryAgain"),
                              helpTitle: d("common.getHelp")) { Task { await ros.load(ros.selected) } }
                } else if !ros.accessReady {
                    ContentUnavailableView(d("m.ros.locked"), systemImage: "lock", description: Text(d("m.ros.lockedNote")))
                        .frame(minHeight: 200)
                } else if ros.loading.contains(ros.selected) && ros.tables[ros.selected] == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                } else if ros.records.isEmpty {
                    ContentUnavailableView(d("m.ros.empty", ["resource": d("m.ros.resource." + ros.selected.key)]), systemImage: "tray")
                        .frame(minHeight: 200)
                } else {
                    recordsTable(ros)
                    if let id = selection, let record = ros.records.first(where: { $0.id == id }) {
                        recordInspector(record, ros: ros, d: d)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// The records as a table: the first eight properties, one row per
    /// record; a click selects it for the inspector below.
    private func recordsTable(_ ros: RouterOSWorkspaceModel) -> some View {
        let columns = Array(ros.columns.prefix(compact ? 3 : 8))
        let records = ros.records
        let shown = Array(records.prefix(500))
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ForEach(columns, id: \.self) { key in
                    Text(key).font(.caption.weight(.semibold)).foregroundStyle(WTColor.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            LazyVStack(spacing: 0) {
                ForEach(shown) { r in
                    Button { selection = selection == r.id ? nil : r.id } label: {
                        HStack(spacing: 8) {
                            ForEach(columns, id: \.self) { key in
                                Text(r.fields[key].flatMap { $0.isEmpty ? nil : $0 } ?? "—")
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .help(r.fields[key] ?? "")
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(selection == r.id ? Color.accentColor.opacity(0.15) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if device.viewerCanWrite && r.isAddressable {
                            Button(d("m.edit")) { editor = EditorState(record: r) }
                            Button(d("m.delete"), role: .destructive) { deleting = r }
                        }
                    }
                    Divider().opacity(0.5)
                }
            }
            if records.count > shown.count {
                Text(d("m.ros.more", ["n": "\(records.count - shown.count)"]))
                    .font(.footnote).foregroundStyle(WTColor.textSecondary).padding(10)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .wtCard(radius: 14, padding: 0)
    }

    private func recordInspector(_ r: RouterOSRecord, ros: RouterOSWorkspaceModel, d: DeviceStrings) -> some View {
        MacSection(r.isAddressable ? r.id : d("m.ros.properties"), accessory: {
            if device.viewerCanWrite && r.isAddressable {
                HStack {
                    Button(d("m.edit")) { editor = EditorState(record: r) }.disabled(ros.working)
                    Button(d("m.delete"), role: .destructive) { deleting = r }.disabled(ros.working)
                }
            }
        }) {
            ForEach(Array(r.visibleFields.enumerated()), id: \.offset) { i, f in
                if i > 0 { RowDivider() }
                ValueRow(label: f.key, value: f.value.isEmpty ? "—" : f.value, mono: true)
            }
        }
    }

    private func message(_ e: String) -> String {
        return e == "timeout" ? d("m.error.timeout") : (e == "offline" ? d("m.error.offline") : e)
    }

    private func noticeKey(_ n: RouterOSWorkspaceModel.Notice) -> String {
        switch n {
        case .added: return "added"
        case .updated: return "updated"
        case .deleted: return "deleted"
        case .accessSaved: return "access"
        }
    }
}

/// Saving RouterOS API access: the saved Winbox account, or a username and
/// password (verified by the hub before it is stored).
struct RouterOSAccessCard: View {
    let ros: RouterOSWorkspaceModel
    let d: DeviceStrings
    let canEdit: Bool
    let done: () -> Void
    @State private var username = ""
    @State private var password = ""
    @State private var port = ""
    @State private var useTLS = false
    @State private var advanced = false

    var body: some View {
        let cap = ros.overview?.capability ?? RouterOSCapability()
        MacSection(d("m.ros.access")) {
            MacRow(d("m.ros.accessTitle"), detail: cap.lastError ?? d("m.ros.accessNote"), symbol: "key.horizontal", tint: .heroWarn) {
                if ros.savingAccess { ProgressView().controlSize(.small) }
            }
            if canEdit {
                if cap.hasSavedWinbox {
                    RowDivider(inset: 48)
                    MacRow(d("m.ros.savedWinbox"), detail: d("m.ros.savedWinboxNote")) {
                        Button(d("m.ros.useSaved")) {
                            Task { if await ros.configureAccess(username: "", password: "", port: Int(port), useTLS: useTLS, useSavedWinbox: true) { done() } }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(ros.savingAccess)
                    }
                }
                RowDivider(inset: 48)
                MacRow(d("m.ros.username")) {
                    TextField("admin", text: $username).textFieldStyle(.roundedBorder).frame(width: 200)
                }
                RowDivider(inset: 48)
                MacRow(d("m.ros.password")) {
                    SecureField(d("m.ros.password"), text: $password).textFieldStyle(.roundedBorder).frame(width: 200)
                }
                RowDivider(inset: 48)
                DisclosureGroup(d("m.ros.advanced"), isExpanded: $advanced) {
                    HStack {
                        TextField(useTLS ? "8729" : "8728", text: $port).textFieldStyle(.roundedBorder).frame(width: 90)
                        Toggle(d("m.ros.tls"), isOn: $useTLS)
                        Spacer()
                    }
                    .padding(.top, 6)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                RowDivider()
                HStack {
                    Spacer()
                    Button(d("m.ros.verify")) {
                        let pw = password
                        password = ""
                        Task { if await ros.configureAccess(username: username, password: pw, port: Int(port), useTLS: useTLS, useSavedWinbox: false) { done() } }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(ros.savingAccess || username.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
                }
                .padding(10)
            }
        }
        .onAppear {
            if username.isEmpty { username = cap.preferredUsername ?? "admin" }
            if let p = cap.apiPort { port = String(p) }
            useTLS = cap.apiTLS
        }
    }
}

/// The record editor: property / value rows (the web's key-value editor).
struct RouterOSEditorSheet: View {
    let d: DeviceStrings
    let resource: String
    let record: RouterOSRecord?
    /// The router's message after a failed save, shown in the sheet.
    let failure: () -> String?
    let save: ([String: String]) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [RouterOSEditor.Row] = []
    @State private var problem: String?
    @State private var saving = false
    @State private var failedOnRouter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(record == nil ? d("m.ros.addTitle", ["resource": resource]) : d("m.ros.editTitle", ["id": record?.id ?? ""]))
                .font(.title3.bold())
            Text(d("m.ros.editorNote")).font(.footnote).foregroundStyle(WTColor.textSecondary)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach($rows) { $row in
                        HStack {
                            TextField(d("m.ros.property"), text: $row.key).textFieldStyle(.roundedBorder).frame(width: 180)
                            TextField(d("m.ros.value"), text: $row.value).textFieldStyle(.roundedBorder)
                            Button { rows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .disabled(rows.count == 1)
                                .help(d("m.remove"))
                        }
                        .font(.body.monospaced())
                    }
                }
            }
            .frame(minHeight: 160, maxHeight: 360)
            Button { rows.append(.init()) } label: { Label(d("m.ros.addProperty"), systemImage: "plus") }
                .buttonStyle(.borderless)
            if let problem {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WTColor.danger)
                    Text(problem).font(.subheadline).foregroundStyle(WTColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if failedOnRouter { WTGetHelpButton(d("common.getHelp"), style: .link) }
                }
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button(d("m.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(d("m.save")) {
                    switch RouterOSEditor.fields(rows, original: record) {
                    case .failure(.noFields): problem = d("m.ros.editorRequired")
                    case .failure(.noChanges): problem = d("m.ros.noChanges")
                    case .success(let fields):
                        saving = true
                        failedOnRouter = false
                        Task {
                            let ok = await save(fields)
                            saving = false
                            if ok {
                                dismiss()
                            } else {
                                failedOnRouter = true
                                problem = failure() ?? d("m.ros.saveFailed")
                            }
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving)
            }
        }
        .padding(20)
        .dsSheetFrame(width: 560)
        .onAppear { if rows.isEmpty { rows = RouterOSEditor.rows(for: record) } }
    }
}

/// A downloaded backup, saved with the system's save panel.
struct DownloadedFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data
    let filename: String

    init(data: Data, filename: String) {
        self.data = data
        self.filename = filename
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        filename = configuration.file.filename ?? "backup"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
