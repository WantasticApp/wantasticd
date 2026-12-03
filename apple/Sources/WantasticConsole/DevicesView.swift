// The window is AppKit-hosted SwiftUI (NSPasteboard, NSImage, WKWebView via
// NSViewRepresentable, navigationSubtitle): macOS only. The stores, session
// and strings beside it build for every platform the package declares.
#if os(macOS)
import AppKit
import SwiftUI
import WantasticConsoleAPI

/// Devices: a table keyed by peer id, with search, sort and live status.
struct DevicesView: View {
    let session: ConsoleSession
    let open: (String) -> Void
    @State private var store: DevicesStore
    @State private var selection: Set<String> = []
    @State private var renaming: Peer?
    @State private var removing: Peer?
    @Environment(\.consoleStrings) private var s

    init(session: ConsoleSession, open: @escaping (String) -> Void) {
        self.session = session
        self.open = open
        _store = State(initialValue: DevicesStore(session: session))
    }

    var body: some View {
        LoadableContent(data: store.peers, retry: { await store.refresh() }) { _ in
            VStack(alignment: .leading, spacing: 0) {
                StaleBanner(data: store.peers).padding(.horizontal, 12).padding(.top, 6)
                table
            }
        }
        .navigationTitle(s("nav.devices"))
        .navigationSubtitle(s("devices.count", ["count": "\(store.peers.value?.count ?? 0)"]))
        .searchable(text: $store.search, placement: .toolbar, prompt: s("devices.search"))
        .task(id: session.refreshToken) { await store.run() }
        .sheet(item: $renaming) { peer in
            RenameSheet(name: peer.name) { name in
                Task { await store.rename(peer.id, to: name) }
            }
        }
        .confirmationDialog(RemoveText.title(s, removing, thisMac: removing.map(store.isThisMac) ?? false),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { peer in
            Button(RemoveText.confirm(s, thisMac: store.isThisMac(peer)), role: .destructive) {
                Task { await store.remove(peer.id) }
            }
            Button(s("common.cancel"), role: .cancel) {}
        } message: { peer in
            Text(RemoveText.body(s, thisMac: store.isThisMac(peer)))
        }
        .alert(store.actionError ?? "", isPresented: Binding(get: { store.actionError != nil },
                                                             set: { if !$0 { store.actionError = nil } })) {
            Button(s("common.close"), role: .cancel) {}
        }
    }

    private var table: some View {
        let rows = store.visible
        return Table(of: Peer.self, selection: $selection, sortOrder: $store.sortOrder) {
            TableColumn(s("devices.col.name"), sortUsing: KeyPathComparator(\Peer.sortName)) { peer in
                HStack(spacing: 6) {
                    Text(peer.displayName)
                    if store.isThisMac(peer) {
                        Text(s("devices.thisMac"))
                            .font(.caption)
                            .padding(.horizontal, 4)
                            .background(.quaternary, in: Capsule())
                    }
                }
                // VoiceOver reads a row as "Name, Online, 10.x.y.z".
                .accessibilityElement(children: .ignore)
                .accessibilityLabel([peer.displayName, s.presence(online: peer.isOnline, lastSeen: peer.lastSeen),
                                     peer.assignedIp].filter { !$0.isEmpty }.joined(separator: ", "))
            }
            TableColumn(s("devices.col.status"), sortUsing: KeyPathComparator(\Peer.sortStatus)) { peer in
                PresenceLabel(online: peer.isOnline, lastSeen: peer.lastSeen)
            }
            .width(min: 90, ideal: 120)
            TableColumn(s("devices.col.ip"), sortUsing: KeyPathComparator(\Peer.sortIP)) { peer in
                Text(s.ltr(peer.assignedIp)).monospacedDigit().textSelection(.enabled)
            }
            .width(min: 90, ideal: 110)
            TableColumn(s("devices.col.os"), sortUsing: KeyPathComparator(\Peer.sortSystem)) { peer in
                Text(peer.fingerprint?.summary.isEmpty == false ? peer.fingerprint!.summary : peer.deviceFamily)
                    .foregroundStyle(.secondary)
            }
            TableColumn(s("devices.col.lastSeen"), sortUsing: KeyPathComparator(\Peer.sortLastSeen)) { peer in
                Text(peer.isOnline ? s("status.online") : peer.lastSeen.map { s.relative($0) } ?? s("status.never"))
                    .foregroundStyle(.secondary)
            }
            TableColumn(s("devices.col.tags")) { peer in
                Text(peer.tags.joined(separator: ", ")).foregroundStyle(.secondary)
            }
        } rows: {
            ForEach(rows, id: \.id) { peer in
                TableRow(peer)
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let peer = rows.first(where: { $0.id == id }) {
                menu(for: peer)
            }
        } primaryAction: { ids in
            if let id = ids.first { open(id) }
        }
        .onDeleteCommand {
            guard session.canWrite else { return }
            if let id = selection.first, let peer = rows.first(where: { $0.id == id }) { removing = peer }
        }
        .overlay {
            if rows.isEmpty {
                if store.search.isEmpty {
                    ContentUnavailableView(s("devices.empty"), systemImage: "desktopcomputer")
                } else {
                    ContentUnavailableView(s("devices.noMatch", ["query": store.search]), systemImage: "magnifyingglass")
                }
            }
        }
    }

    @ViewBuilder private func menu(for peer: Peer) -> some View {
        Button(s("detail.info")) { open(peer.id) }
        Button(s("devices.rename")) { renaming = peer }
            .needsConnection(session)
        Button(s("devices.copyIP")) { copy(peer.assignedIp) }
            .disabled(peer.assignedIp.isEmpty)
        Button(s("common.openInBrowser")) { session.open(.device(id: peer.id)) }
        Divider()
        Button(s("devices.remove"), role: .destructive) { removing = peer }
            .needsConnection(session)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The remove confirmation; removing the Mac the app runs on says that its
/// own tunnel stops working.
enum RemoveText {
    static func title(_ s: ConsoleStrings, _ peer: Peer?, thisMac: Bool) -> String {
        s(thisMac ? "devices.removeThisMacTitle" : "devices.removeTitle", ["name": peer?.displayName ?? ""])
    }

    static func body(_ s: ConsoleStrings, thisMac: Bool) -> String {
        s(thisMac ? "devices.removeThisMacBody" : "devices.removeBody")
    }

    static func confirm(_ s: ConsoleStrings, thisMac: Bool) -> String {
        s(thisMac ? "devices.removeThisMacConfirm" : "devices.removeConfirm")
    }
}

struct RenameSheet: View {
    @State var name: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.consoleStrings) private var s
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(s("devices.renameTitle")).font(.headline)
            TextField(s("devices.name"), text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(commit)
            HStack {
                Spacer()
                Button(s("common.cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(s("common.save"), action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
        .onAppear { focused = true }
    }

    private func commit() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        save(name)
        dismiss()
    }
}

/// Device detail (basic): status, addresses, endpoint, client, dates,
/// traffic, notes, offline alert, ping, rename and remove. Live while open.
struct DeviceDetailView: View {
    let session: ConsoleSession
    @State private var store: DeviceDetailStore
    @State private var renaming = false
    @State private var removing = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.consoleStrings) private var s

    init(session: ConsoleSession, peerID: String) {
        self.session = session
        _store = State(initialValue: DeviceDetailStore(peerID: peerID, session: session))
    }

    var body: some View {
        LoadableContent(data: store.peer, retry: { await store.refresh() }) { peer in
            Form {
                Section {
                    StaleBanner(data: store.peer)
                    LabeledContent(s("devices.col.status")) {
                        PresenceLabel(online: peer.isOnline, lastSeen: peer.lastSeen)
                    }
                    copyable(s("detail.vpnIP"), peer.assignedIp)
                    if !peer.allowedIps.isEmpty {
                        copyable(s("detail.addresses"), peer.allowedIps.joined(separator: ", "))
                    }
                    if !peer.endpoint.isEmpty { copyable(s("detail.endpoint"), peer.endpoint) }
                    if !peer.endpointCountryName.isEmpty || !peer.endpointCountryCode.isEmpty {
                        LabeledContent(s("detail.country"), value: peer.endpointCountryName.isEmpty ? peer.endpointCountryCode : peer.endpointCountryName)
                    }
                    if !peer.clientType.isEmpty { LabeledContent(s("detail.client"), value: peer.clientType) }
                    if let os = peer.fingerprint?.summary, !os.isEmpty { LabeledContent(s("detail.os"), value: os) }
                    if let created = peer.createdAt { LabeledContent(s("detail.added"), value: s.date(created)) }
                    if !peer.isOnline, let seen = peer.lastSeen { LabeledContent(s("detail.lastSeen"), value: s.date(seen)) }
                    LabeledContent(s("detail.traffic"), value: s("overview.trafficValue", [
                        "rx": s.bytes(store.stats.value?.rxBytes ?? peer.rxBytes),
                        "tx": s.bytes(store.stats.value?.txBytes ?? peer.txBytes),
                    ]))
                    copyable(s("detail.publicKey"), peer.publicKey)
                } header: {
                    Text(s("detail.info")).accessibilityAddTraits(.isHeader)
                }

                Section {
                    Toggle(s("detail.alert"), isOn: Binding(get: { peer.notificationEnabled },
                                                            set: { on in Task { await store.setAlert(on) } }))
                        .needsConnection(session)
                    HStack {
                        Button(store.pinging ? s("detail.pinging") : s("detail.ping")) { Task { await store.ping() } }
                            .disabled(store.pinging)
                            .needsConnection(session)
                        if store.pinging { ProgressView().controlSize(.small) }
                        if let result = store.pingResult { Text(result).foregroundStyle(.secondary) }
                    }
                }

                Section {
                    if store.editingNotes {
                        TextEditor(text: $store.notesDraft)
                            .frame(minHeight: 100)
                            .accessibilityLabel(s("detail.notes"))
                        HStack {
                            Spacer()
                            Button(s("common.cancel")) {
                                store.notesDraft = peer.notes
                                store.editingNotes = false
                            }
                            Button(s("common.save")) { Task { await store.saveNotes() } }
                                .disabled(store.savingNotes)
                                .needsConnection(session)
                        }
                    } else {
                        Text(peer.notes.isEmpty ? s("detail.notesEmpty") : peer.notes)
                            .foregroundStyle(peer.notes.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                        Button(s("common.edit")) { store.editingNotes = true }
                            .needsConnection(session)
                    }
                } header: {
                    Text(s("detail.notes")).accessibilityAddTraits(.isHeader)
                }

                Section {
                    browserLink(s("detail.wusp"), "wusp", peer.id)
                    browserLink(s("detail.winbox"), "winbox", peer.id)
                    browserLink(s("detail.ssh"), "terminal", peer.id)
                    browserLink(s("detail.tools"), "tools", peer.id)
                    browserLink(s("detail.backups"), "backups", peer.id)
                } header: {
                    Text(s("detail.more")).accessibilityAddTraits(.isHeader)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(peer.displayName)
            .toolbar {
                ToolbarItemGroup {
                    Button(s("devices.rename")) { renaming = true }
                        .needsConnection(session)
                    Button(s("devices.remove"), role: .destructive) { removing = true }
                        .needsConnection(session)
                }
            }
            .sheet(isPresented: $renaming) {
                RenameSheet(name: peer.name) { name in Task { await store.rename(to: name) } }
            }
            .confirmationDialog(RemoveText.title(s, peer, thisMac: store.isThisMac), isPresented: $removing) {
                Button(RemoveText.confirm(s, thisMac: store.isThisMac), role: .destructive) {
                    Task { if await store.remove() { dismiss() } }
                }
                Button(s("common.cancel"), role: .cancel) {}
            } message: {
                Text(RemoveText.body(s, thisMac: store.isThisMac))
            }
        }
        .task(id: session.refreshToken) { await store.run() }
        .alert(store.actionError ?? "", isPresented: Binding(get: { store.actionError != nil },
                                                             set: { if !$0 { store.actionError = nil } })) {
            Button(s("common.close"), role: .cancel) {}
        }
    }

    private func copyable(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(s.ltr(value))
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
                .contextMenu {
                    Button(s("common.copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                    }
                }
        }
    }

    private func browserLink(_ title: String, _ section: String, _ id: String) -> some View {
        Button {
            session.open(.device(id: id, section: section))
        } label: {
            Label(title, systemImage: "arrow.up.forward.square")
        }
        .buttonStyle(.link)
        .help(s("nav.opensInBrowser"))
    }
}

#endif
