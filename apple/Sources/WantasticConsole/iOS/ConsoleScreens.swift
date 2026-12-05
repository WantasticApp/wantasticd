#if os(iOS)
import SwiftUI
import UIKit
import WantasticConsoleAPI
import WebKit

// MARK: - Overview

struct OverviewScreen: View {
    let session: ConsoleSession
    let showDevice: (String) -> Void
    @State private var store: OverviewStore
    @Environment(\.consoleStrings) private var s

    init(session: ConsoleSession, showDevice: @escaping (String) -> Void) {
        self.session = session
        self.showDevice = showDevice
        _store = State(initialValue: OverviewStore(session: session))
    }

    var body: some View {
        LoadableContent(data: store.summary, retry: { await store.refresh() }) { summary in
            List {
                if store.summary.fromCache || store.summary.error != nil {
                    Section { StaleBanner(data: store.summary) }
                }
                Section {
                    thisDevice
                    ConsoleSummaryTiles(summary: summary, loading: false)
                        .dashboardRow(bottom: WTSpace.xs)
                }
                Section {
                    uptime(summary.uptime)
                    LabeledContent(s("overview.traffic"),
                                   value: s("overview.trafficValue", ["rx": s.bytes(summary.bytesRx), "tx": s.bytes(summary.bytesTx)]))
                    LabeledContent(s("overview.plan"), value: plan(summary.subscription))
                }
                .font(WTType.body)
                Section(s("overview.activity")) {
                    if summary.activity.isEmpty {
                        Text(s("overview.activityNone")).foregroundStyle(WTColor.textSecondary)
                    }
                    ForEach(summary.activity) { item in
                        HStack(spacing: WTSpace.m) {
                            WTIconCircle(Self.activitySymbol(item.type), tint: Self.activityTint(item.type))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).font(WTType.rowTitle).lineLimit(2)
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                                }
                            }
                            Spacer(minLength: WTSpace.s)
                            if let at = item.timestamp {
                                Text(s.relative(at)).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
            .refreshable { await store.refresh() }
        }
        .navigationTitle(s("nav.overview"))
        .task(id: session.refreshToken) { await store.run() }
    }

    static func activitySymbol(_ type: String) -> String {
        switch type {
        case "ssh": return "terminal.fill"
        case "winbox": return "macwindow"
        case "login": return "person.badge.key.fill"
        default: return "clock.fill"
        }
    }

    static func activityTint(_ type: String) -> WTTint {
        switch type {
        case "ssh": return .devices
        case "winbox": return .relay
        case "login": return .exit
        default: return .exitOff
        }
    }

    /// "This iPhone": name, IP and an online word with its dot (never colour alone).
    @ViewBuilder private var thisDevice: some View {
        switch store.thisMac {
        case .inAccount(let peer):
            Button {
                showDevice(peer.id)
            } label: {
                HStack(spacing: WTSpace.m) {
                    WTIconCircle("iphone", tint: peer.isOnline ? .direct : .exitOff, size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s("overview.thisMac")).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                        Text(peer.displayName).font(WTType.cardTitle).foregroundStyle(.primary)
                        Text(s.ltr(peer.assignedIp)).font(WTType.rowDetail.monospaced()).foregroundStyle(WTColor.textSecondary)
                    }
                    Spacer(minLength: WTSpace.s)
                    PresenceLabel(online: peer.isOnline, lastSeen: peer.lastSeen).font(WTType.rowDetail)
                }
                .wtCard()
            }
            .buttonStyle(.plain)
            .accessibilityHint(s("overview.thisMacShow"))
            .dashboardRow(bottom: WTSpace.m)
        case .otherAccount:
            Label(s("overview.thisMacOther"), systemImage: "iphone")
                .font(WTType.body)
                .foregroundStyle(WTColor.textSecondary)
                .wtCard()
                .dashboardRow(bottom: WTSpace.m)
        case .unknown:
            EmptyView()
        }
    }

    @ViewBuilder private func uptime(_ uptime: FleetUptime?) -> some View {
        // Average of the days that have data; days with no data are skipped.
        if let uptime, let percent = uptime.percentSkippingNoData {
            LabeledContent(s("overview.uptime"),
                           value: s("overview.uptimeValue", ["percent": s.percent(percent), "days": "\(uptime.daysWithData)"]))
        } else {
            LabeledContent(s("overview.uptime"), value: s("overview.uptimeNone"))
        }
    }

    private func plan(_ sub: SubscriptionSummary?) -> String {
        guard let sub else { return "—" }
        let status = sub.status.isEmpty ? "" : " · " + s.subscriptionStatus(sub.status)
        return s.tier(sub.tier) + status
    }
}

// MARK: - Devices

struct DevicesScreen: View {
    let session: ConsoleSession
    @State private var store: DevicesStore
    @State private var renaming: Peer?
    @State private var newName = ""
    @State private var removing: Peer?
    /// 0 name, 1 status, 2 last seen.
    @State private var sortKey = 0
    @Environment(\.consoleStrings) private var s
    @Environment(\.openURL) private var openURL

    init(session: ConsoleSession) {
        self.session = session
        _store = State(initialValue: DevicesStore(session: session))
    }

    var body: some View {
        LoadableContent(data: store.peers, retry: { await store.refresh() }) { _ in
            let rows = store.visible
            List {
                StaleBanner(data: store.peers)
                if rows.isEmpty {
                    if store.search.isEmpty {
                        ContentUnavailableView(s("devices.empty"), systemImage: "desktopcomputer")
                    } else {
                        ContentUnavailableView(s("devices.noMatch", ["query": store.search]), systemImage: "magnifyingglass")
                    }
                }
                // Keyed by the console's peer id, never by name or IP.
                ForEach(rows, id: \.id) { peer in
                    NavigationLink(value: peer.id) { DeviceRow(peer: peer, thisDevice: store.isThisMac(peer)) }
                        .swipeActions {
                            Button(s("devices.remove"), role: .destructive) { removing = peer }
                            Button(s("devices.rename")) {
                                newName = peer.name
                                renaming = peer
                            }
                        }
                        .contextMenu {
                            Button(s("devices.copyIP"), systemImage: "doc.on.doc") { UIPasteboard.general.string = peer.assignedIp }
                                .disabled(peer.assignedIp.isEmpty)
                            Button(s("common.openInBrowser"), systemImage: "safari") { session.open(.device(id: peer.id)) }
                        }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
            .refreshable { await store.refresh() }
        }
        .navigationTitle(s("nav.devices"))
        .searchable(text: $store.search, prompt: s("devices.search"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker(s("devices.col.name"), selection: Binding(get: { sortKey }, set: { sort(by: $0) })) {
                        Text(s("devices.col.name")).tag(0)
                        Text(s("devices.col.status")).tag(1)
                        Text(s("devices.col.lastSeen")).tag(2)
                    }
                } label: {
                    Label(s("devices.col.name"), systemImage: "arrow.up.arrow.down")
                }
                .accessibilityIdentifier("devicesSort")
            }
        }
        .task(id: session.refreshToken) { await store.run() }
        .alert(s("devices.renameTitle"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(s("devices.name"), text: $newName)
            Button(s("common.cancel"), role: .cancel) {}
            Button(s("common.save")) {
                if let peer = renaming { Task { await store.rename(peer.id, to: newName) } }
            }
        }
        .confirmationDialog(RemoveTextIOS.title(s, removing, thisDevice: removing.map(store.isThisMac) ?? false),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { peer in
            Button(RemoveTextIOS.confirm(s, thisDevice: store.isThisMac(peer)), role: .destructive) {
                Task { await store.remove(peer.id) }
            }
            Button(s("common.cancel"), role: .cancel) {}
        } message: { peer in
            Text(RemoveTextIOS.body(s, thisDevice: store.isThisMac(peer)))
        }
        .alert(store.actionError ?? "", isPresented: Binding(get: { store.actionError != nil },
                                                             set: { if !$0 { store.actionError = nil } })) {
            Button(s("common.getHelp")) { openURL(WTHelp.docsURL) }
            Button(s("common.close"), role: .cancel) {}
        }
    }

    private func sort(by key: Int) {
        sortKey = key
        switch key {
        case 1: store.sortOrder = [KeyPathComparator(\Peer.sortStatus)]
        case 2: store.sortOrder = [KeyPathComparator(\Peer.sortLastSeen)]
        default: store.sortOrder = [KeyPathComparator(\Peer.sortName)]
        }
    }
}

struct DeviceRow: View {
    let peer: Peer
    let thisDevice: Bool
    @Environment(\.consoleStrings) private var s

    var body: some View {
        HStack(spacing: WTSpace.m) {
            WTIconCircle(Self.symbol(peer), tint: peer.isOnline ? .direct : .exitOff)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: WTSpace.s) {
                    Text(peer.displayName).font(WTType.rowTitle).lineLimit(1).truncationMode(.middle)
                    if thisDevice {
                        Text(s("devices.thisMac"))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(WTTint.exit.top.opacity(0.12), in: Capsule())
                    }
                }
                Text(detail).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary).lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "10.255.0.6 · macOS · Online" (the status as a word, not colour alone).
    private var detail: String {
        let os = peer.fingerprint?.summary.isEmpty == false ? peer.fingerprint!.summary : peer.deviceFamily
        return [peer.assignedIp.isEmpty ? nil : s.ltr(peer.assignedIp), os.isEmpty ? nil : os,
                s.presence(online: peer.isOnline, lastSeen: peer.lastSeen)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    static func symbol(_ peer: Peer) -> String {
        let family = (peer.deviceFamily + " " + (peer.fingerprint?.summary ?? "")).lowercased()
        if family.contains("ios") || family.contains("iphone") || family.contains("android") { return "iphone" }
        if family.contains("router") || family.contains("mikrotik") || family.contains("openwrt") { return "wifi.router.fill" }
        if family.contains("linux") || family.contains("server") { return "server.rack" }
        return "laptopcomputer"
    }
}

/// The removal texts, with the "this iPhone" wording when it is this device.
enum RemoveTextIOS {
    static func title(_ s: ConsoleStrings, _ peer: Peer?, thisDevice: Bool) -> String {
        s(thisDevice ? "devices.removeThisMacTitle" : "devices.removeTitle", ["name": peer?.displayName ?? ""])
    }

    static func body(_ s: ConsoleStrings, thisDevice: Bool) -> String {
        s(thisDevice ? "devices.removeThisMacBody" : "devices.removeBody")
    }

    static func confirm(_ s: ConsoleStrings, thisDevice: Bool) -> String {
        s(thisDevice ? "devices.removeThisMacConfirm" : "devices.removeConfirm")
    }
}

// MARK: - Device detail

struct DeviceDetailScreen: View {
    let session: ConsoleSession
    @State private var store: DeviceDetailStore
    @State private var renaming = false
    @State private var newName = ""
    @State private var removing = false
    @Environment(\.consoleStrings) private var s
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    init(session: ConsoleSession, peerID: String) {
        self.session = session
        _store = State(initialValue: DeviceDetailStore(peerID: peerID, session: session))
    }

    var body: some View {
        LoadableContent(data: store.peer, retry: { await store.refresh() }) { peer in
            Form {
                Section {
                    VStack(spacing: WTSpace.m) {
                        WTIconCircle(DeviceRow.symbol(peer), tint: peer.isOnline ? .direct : .exitOff, size: 56,
                                     gradient: true)
                        Text(peer.displayName).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                        WTStatusCapsule(s.presence(online: peer.isOnline, lastSeen: peer.lastSeen),
                                        symbol: peer.isOnline ? "circle.fill" : "circle",
                                        tint: peer.isOnline ? .direct : .exitOff)
                    }
                    .frame(maxWidth: .infinity)
                    .wtCard()
                    .accessibilityElement(children: .combine)
                    .dashboardRow(bottom: 0)
                }
                Section {
                    StaleBanner(data: store.peer)
                    copyable(s("detail.vpnIP"), peer.assignedIp)
                    if !peer.allowedIps.isEmpty { copyable(s("detail.addresses"), peer.allowedIps.joined(separator: ", ")) }
                    if !peer.endpoint.isEmpty { copyable(s("detail.endpoint"), peer.endpoint) }
                    if !peer.endpointCountryName.isEmpty || !peer.endpointCountryCode.isEmpty {
                        LabeledContent(s("detail.country"),
                                       value: peer.endpointCountryName.isEmpty ? peer.endpointCountryCode : peer.endpointCountryName)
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
                    Text(s("detail.info"))
                }

                Section {
                    Toggle(s("detail.alert"), isOn: Binding(get: { peer.notificationEnabled },
                                                            set: { on in Task { await store.setAlert(on) } }))
                        .needsConnection(session)
                    Button {
                        Task { await store.ping() }
                    } label: {
                        HStack {
                            Text(store.pinging ? s("detail.pinging") : s("detail.ping"))
                            Spacer()
                            if store.pinging { ProgressView() }
                        }
                    }
                    .disabled(store.pinging)
                    .needsConnection(session)
                    if let result = store.pingResult { Text(result).foregroundStyle(.secondary) }
                }

                Section(s("detail.notes")) {
                    if store.editingNotes {
                        TextEditor(text: $store.notesDraft)
                            .frame(minHeight: 100)
                            .accessibilityLabel(s("detail.notes"))
                        HStack {
                            Button(s("common.cancel")) {
                                store.notesDraft = peer.notes
                                store.editingNotes = false
                            }
                            Spacer()
                            Button(s("common.save")) { Task { await store.saveNotes() } }
                                .disabled(store.savingNotes)
                        }
                        .buttonStyle(.borderless)
                    } else {
                        Text(peer.notes.isEmpty ? s("detail.notesEmpty") : peer.notes)
                            .foregroundStyle(peer.notes.isEmpty ? .secondary : .primary)
                        Button(s("common.edit")) { store.editingNotes = true }
                            .needsConnection(session)
                    }
                }

                Section {
                    browserLink(s("detail.wusp"), "wusp", peer.id)
                    browserLink(s("detail.winbox"), "winbox", peer.id)
                    browserLink(s("detail.ssh"), "terminal", peer.id)
                    browserLink(s("detail.tools"), "tools", peer.id)
                    browserLink(s("detail.backups"), "backups", peer.id)
                } header: {
                    Text(s("detail.more"))
                }

                Section {
                    Button(s("devices.rename")) {
                        newName = peer.name
                        renaming = true
                    }
                    .needsConnection(session)
                    Button(RemoveTextIOS.confirm(s, thisDevice: store.isThisMac), role: .destructive) { removing = true }
                        .needsConnection(session)
                }
            }
            .denseList()
            .navigationTitle(peer.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.refresh() }
            .alert(s("devices.renameTitle"), isPresented: $renaming) {
                TextField(s("devices.name"), text: $newName)
                Button(s("common.cancel"), role: .cancel) {}
                Button(s("common.save")) { Task { await store.rename(to: newName) } }
            }
            .confirmationDialog(RemoveTextIOS.title(s, peer, thisDevice: store.isThisMac), isPresented: $removing,
                                titleVisibility: .visible) {
                Button(RemoveTextIOS.confirm(s, thisDevice: store.isThisMac), role: .destructive) {
                    Task { if await store.remove() { dismiss() } }
                }
                Button(s("common.cancel"), role: .cancel) {}
            } message: {
                Text(RemoveTextIOS.body(s, thisDevice: store.isThisMac))
            }
        }
        .task(id: session.refreshToken) { await store.run() }
        .alert(store.actionError ?? "", isPresented: Binding(get: { store.actionError != nil },
                                                             set: { if !$0 { store.actionError = nil } })) {
            Button(s("common.getHelp")) { openURL(WTHelp.docsURL) }
            Button(s("common.close"), role: .cancel) {}
        }
    }

    private func copyable(_ title: String, _ value: String) -> some View {
        // Selection would copy the left-to-right isolate Arabic adds for
        // display; the menu copies the plain value.
        let shown = s.ltr(value)
        return LabeledContent(title) {
            let text = Text(shown)
                .font(.body.monospaced())
                .lineLimit(2)
                .truncationMode(.middle)
            if shown == value {
                text.textSelection(.enabled)
            } else {
                text
            }
        }
        .contextMenu {
            Button(s("common.copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = value }
        }
    }

    private func browserLink(_ title: String, _ section: String, _ id: String) -> some View {
        Button {
            session.open(.device(id: id, section: section))
        } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "arrow.up.forward.app")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(s("nav.opensInBrowser"))
            }
        }
    }
}

// MARK: - Account, deletion, billing

/// Account: profile (read-only), Sign out and Delete account (App Review
/// 5.1.1(v)); after a deletion of this device's account its tunnel is
/// signed out too (ConsoleHost.tunnelAccountDeleted).
struct AccountScreen: View {
    let session: ConsoleSession
    @State private var store: AccountStore
    @State private var deletion: AccountDeletion?
    @Environment(\.consoleStrings) private var s

    init(session: ConsoleSession) {
        self.session = session
        _store = State(initialValue: AccountStore(session: session))
    }

    var body: some View {
        LoadableContent(data: store.account, retry: { await store.refresh() }) { account in
            Form {
                Section {
                    HStack(spacing: WTSpace.m) {
                        WTInitialsCircle(account.fullName.isEmpty ? account.email : account.fullName, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.fullName.isEmpty ? s.ltr(account.email) : account.fullName)
                                .font(WTType.cardTitle)
                            Text(s.tier(store.subscription.value?.tier ?? account.tier))
                                .font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .wtCard()
                    .accessibilityElement(children: .combine)
                    .dashboardRow(bottom: 0)
                }
                Section {
                    StaleBanner(data: store.account)
                    if !account.fullName.isEmpty { LabeledContent(s("account.name"), value: account.fullName) }
                    LabeledContent(s("account.email"), value: s.ltr(account.email))
                    LabeledContent(s("account.plan"), value: s.tier(store.subscription.value?.tier ?? account.tier))
                    LabeledContent(s("account.devices"), value: account.maxPeers > 0
                        ? s("account.devicesValue", ["count": "\(account.peerCount)", "max": "\(account.maxPeers)"])
                        : s("account.devicesUnlimited", ["count": "\(account.peerCount)"]))
                    if let last = account.lastLogin { LabeledContent(s("account.lastLogin"), value: s.date(last)) }
                    Button(s("account.editInBrowser")) { session.open(.accountProfile) }
                }
                // Plans are bought on the web (owner decision 2026-12-05):
                // one button to the billing page, no Billing screen.
                Section {
                    let free = (store.subscription.value?.tier ?? account.tier) == .free
                    Button { session.open(.billing) } label: {
                        WTIconRow(free ? s("account.upgrade") : s("account.manageSubscription"), symbol: "creditcard", tint: .relay) {
                            Image(systemName: "arrow.up.forward.app").foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("account-billing")
                } footer: {
                    Text(s("account.billingNote"))
                }
                Section {
                    Button { Task { await session.signOut() } } label: {
                        WTIconRow(s("account.signOut"), symbol: "rectangle.portrait.and.arrow.right", tint: .exitOff)
                    }
                    .buttonStyle(.plain)
                } footer: {
                    Text(s("account.signOutNote"))
                }
                Section {
                    Button(role: .destructive) {
                        deletion = AccountDeletion(account: account, session: session)
                    } label: {
                        WTIconRow(s("ui.accountDelete.open"), symbol: "trash.fill", tint: .danger,
                                  titleColor: WTColor.danger)
                    }
                    .buttonStyle(.plain)
                    .needsConnection(session)
                    .accessibilityIdentifier("openAccountDeletion")
                } header: {
                    Text(s("ui.accountDelete.title"))
                } footer: {
                    Text(s("ui.accountDelete.subtitle"))
                }
            }
            .denseList()
            .refreshable { await store.refresh() }
        }
        .navigationTitle(s("nav.account"))
        .task(id: session.refreshToken) { await store.refresh() }
        .sheet(item: Binding(get: { deletion.map(IdentifiedDeletionIOS.init) }, set: { deletion = $0?.model })) { item in
            DeleteAccountSheetIOS(model: item.model).presentationDetents([.large])
        }
    }
}

private struct IdentifiedDeletionIOS: Identifiable {
    let model: AccountDeletion
    var id: ObjectIdentifier { ObjectIdentifier(model) }
}

/// The deletion sheet: what is erased (the web console's text), the email to
/// type, the password unless passwordless, "Keep my account" first.
struct DeleteAccountSheetIOS: View {
    @Bindable var model: AccountDeletion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.consoleStrings) private var s
    @FocusState private var focus: Field?
    /// Set once the sheet shows: the warning haptic before a destructive step.
    @State private var shown = false

    enum Field { case email, password }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(s("ui.accountDelete.dialogTitle"), systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.red)
                        .accessibilityAddTraits(.isHeader)
                    Text(s("ui.accountDelete.dialogNote", ["email": s.ltr(model.email)]))
                }
                Section(s("ui.accountDelete.whatHappens")) {
                    ForEach(["devices", "data", "team", "billing"], id: \.self) { key in
                        Text(s("ui.accountDelete." + key)).font(.callout)
                    }
                }
                Section {
                    TextField(s("ui.accountDelete.typeEmail", ["email": s.ltr(model.email)]), text: $model.typedEmail)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .email)
                        .accessibilityLabel(s("ui.accountDelete.typeEmail", ["email": model.email]))
                        .accessibilityIdentifier("deletionEmail")
                    if model.showsPassword {
                        SecureField(s("ui.accountDelete.password"), text: $model.password)
                            .textContentType(.password)
                            .focused($focus, equals: .password)
                            .accessibilityIdentifier("deletionPassword")
                    } else {
                        Text(s("accountDelete.passwordless")).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let error = model.error {
                    Section {
                        Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        WTGetHelpButton(s("common.getHelp"))
                    }
                }
                if model.offerBrowser {
                    Section {
                        Button(s("accountDelete.inBrowser")) {
                            model.openInBrowser()
                            dismiss()
                        }
                    }
                }
                Section {
                    // The sheet's one prominent button, in the danger colour.
                    Button(role: .destructive) {
                        Task { if await model.delete() { dismiss() } }
                    } label: {
                        HStack(spacing: WTSpace.s) {
                            if model.deleting { ProgressView().tint(.white) }
                            Text(model.deleting ? s("ui.accountDelete.deleting") : s("ui.accountDelete.confirm"))
                        }
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .controlSize(.large)
                    .wtProminentButton(tint: WTColor.danger)
                    .disabled(!model.canDelete)
                    .needsConnection(model.session)
                    .accessibilityIdentifier("confirmDeletion")
                    .dashboardRow(bottom: 0)
                }
            }
            .navigationTitle(s("ui.accountDelete.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(s("ui.accountDelete.cancel")) { dismiss() }
                        .accessibilityIdentifier("cancelDeletion")
                }
            }
            .disabled(model.deleting)
            .interactiveDismissDisabled(model.deleting)
            .onAppear { shown = true }
            .sensoryFeedback(.warning, trigger: shown) { _, now in now }
            .sensoryFeedback(.error, trigger: model.error) { _, new in new != nil }
        }
    }
}

/// Billing: plan and status only. No purchase, price, upgrade, checkout or
/// link to the web billing page (guidelines 3.1.1 and 3.1.3).
struct BillingScreen: View {
    let session: ConsoleSession
    @State private var store: AccountStore
    @Environment(\.consoleStrings) private var s

    init(session: ConsoleSession) {
        self.session = session
        _store = State(initialValue: AccountStore(session: session))
    }

    var body: some View {
        LoadableContent(data: store.subscription, retry: { await store.refresh() }) { sub in
            Form {
                Section {
                    StaleBanner(data: store.subscription)
                    LabeledContent(s("billing.plan"), value: s.tier(sub.tier))
                    if !sub.status.isEmpty { LabeledContent(s("billing.status"), value: s.subscriptionStatus(sub.status)) }
                    if let trial = sub.trialEnd, trial > Date() { LabeledContent(s("billing.trialEnds"), value: s.date(trial)) }
                    if let end = sub.currentPeriodEnd {
                        LabeledContent(sub.cancelAtPeriodEnd ? s("billing.ends") : s("billing.renews"), value: s.date(end))
                    }
                }
            }
            .denseList()
        }
        .navigationTitle(s("nav.billing"))
        .task(id: session.refreshToken) { await store.refresh() }
    }
}

// MARK: - CAPTCHA

/// The math CAPTCHA is an SVG, which UIImage cannot draw: a small web view
/// limited to that one image (no script, no network).
struct CaptchaWebView: UIViewRepresentable {
    let svg: Data

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let html = "<html><head><meta name=\"viewport\" content=\"width=device-width\"></head><body style=\"margin:0;background:#fff\"><img style=\"max-width:100%;max-height:100%\" src=\"data:image/svg+xml;base64,\(svg.base64EncodedString())\"></body></html>"
        view.loadHTMLString(html, baseURL: nil)
    }
}
#endif
