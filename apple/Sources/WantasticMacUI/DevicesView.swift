#if os(macOS)
import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticControl
import WantasticDevicePages
import WantasticKit

enum DeviceFilter: String, CaseIterable, Identifiable {
    case all, online, offline, remote
    var id: String { rawValue }
    var titleKey: String {
        switch self {
        case .all: return "devices.filterAll"
        case .online: return "devices.filterOnline"
        case .offline: return "devices.filterOffline"
        case .remote: return "devices.filterRemote"
        }
    }
}

enum DeviceSort: String, CaseIterable, Identifiable {
    case name, status, lastSeen, type
    var id: String { rawValue }
    var titleKey: String { "devices.sort" + rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// Devices (section 4.3): the account's devices, with click-to-open remote
/// access on every row that reports it, and the device page beside.
struct DevicesPane: View {
    @Bindable var model: MainWindowModel
    @AppStorage("macDevicesListWidth") private var listWidth: Double = Double(MacScale.deviceListWidth)
    @State private var paneWidth: CGFloat = 0
    @State private var filter: DeviceFilter = .all
    @State private var sort: DeviceSort = .status

    var body: some View {
        let session = model.consoleSession()
        Group {
            switch session.phase {
            case .signedIn:
                // Both columns fill the pane top to bottom. A plain stack, not
                // a split view: a split view kept the page wider than the
                // window after a resize.
                // The list's width is draggable (PaneDivider) and clamped so
                // the page always keeps its minimum.
                let pageMin = MacScale.detailMin - MacScale.deviceListWidth - 1
                let fitted = min(CGFloat(listWidth), max(MacScale.deviceListRange.lowerBound, paneWidth - pageMin))
                HStack(spacing: 0) {
                    list
                        .frame(width: paneWidth > 0 ? fitted : MacScale.deviceListWidth)
                        .frame(maxHeight: .infinity)
                    PaneDivider(width: $listWidth, range: MacScale.deviceListRange)
                    detail
                        .frame(minWidth: pageMin, maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
            case .starting:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .signedOut:
                SignedOutPane(model: model)
            case .deleted(let macSignedOut):
                DeletedView(session: session, macSignedOut: macSignedOut)
            }
        }
        .task(id: model.consoleSignedIn) {
            if model.consoleSignedIn { await model.loadRemoteReports() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wantasticRefresh)) { _ in
            guard model.selectedDeviceID == nil else { return }
            Task {
                await model.devices?.refresh()
                await model.loadRemoteReports(force: true)
            }
        }
    }

    private var devices: [Peer] {
        let all = model.devices?.peers.value ?? []
        let filtered = all.filter { d in
            switch filter {
            case .all: return true
            case .online: return d.isOnline
            case .offline: return !d.isOnline
            case .remote: return !model.endpoints(publicKey: d.publicKey).isEmpty
            }
        }
        return filtered.sorted { a, b in
            switch sort {
            case .name: return a.sortName < b.sortName
            case .status: return (a.sortStatus, a.sortName) < (b.sortStatus, b.sortName)
            case .lastSeen: return a.sortLastSeen < b.sortLastSeen
            case .type: return (a.sortSystem, a.sortName) < (b.sortSystem, b.sortName)
            }
        }
    }

    private var list: some View {
        let store = model.devices
        let rows = devices
        return VStack(spacing: 0) {
            HStack {
                if let all = store?.peers.value {
                    Text(model.mac("devices.count", ["online": "\(all.filter(\.isOnline).count)", "total": "\(all.count)"]))
                        .font(.caption).foregroundStyle(WTColor.textSecondary)
                }
                Spacer()
                Menu {
                    Picker(model.mac("toolbar.filter"), selection: $filter) {
                        ForEach(DeviceFilter.allCases) { Text(model.mac($0.titleKey)).tag($0) }
                    }
                    Picker(model.mac("toolbar.sort"), selection: $sort) {
                        ForEach(DeviceSort.allCases) { Text(model.mac($0.titleKey)).tag($0) }
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(model.mac("toolbar.filter"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            List(selection: Binding(get: { model.selectedDeviceID }, set: { model.selectedDeviceID = $0 })) {
                ForEach(rows) { d in
                    DeviceRow(model: model, device: d)
                        .tag(d.id)
                        .contextMenu { DeviceContextMenu(model: model, device: d) }
                }
            }
            .listStyle(.inset)
            .alternatingRowBackgrounds(.disabled)
            .frame(maxHeight: .infinity)
            // Open the first device rather than an empty page.
            .task(id: rows.map(\.id)) {
                if let wanted = model.requestedDeviceID, rows.contains(where: { $0.id == wanted }) {
                    model.selectedDeviceID = wanted
                    model.requestedDeviceID = nil
                } else if model.selectedDeviceID == nil || !rows.contains(where: { $0.id == model.selectedDeviceID }) {
                    model.selectedDeviceID = rows.first?.id
                }
            }
            .overlay {
                if let store {
                    if store.peers.isEmptyAndLoading {
                        ProgressView()
                    } else if let error = store.peers.error, store.peers.value == nil {
                        ErrorCard(title: model.mac("devices.loadFailed"), message: error,
                                  retryTitle: model.deviceStrings("state.tryAgain"), helpTitle: model.strings("help.get")) {
                            Task { await store.refresh() }
                        }
                        .padding()
                    } else if rows.isEmpty {
                        ContentUnavailableView {
                            Label(model.mac("devices.empty"), systemImage: "laptopcomputer.and.iphone")
                        } actions: {
                            Button(model.mac("devices.addDevice")) { model.consoleSession().open(.devices) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let id = model.selectedDeviceID, let device = model.consoleDevice(id: id) {
            DevicePageView(model: model, device: device)
                .id(device.id)
        } else {
            ContentUnavailableView(model.mac("devices.select"), systemImage: "laptopcomputer.and.iphone")
        }
    }
}

/// A Devices row: status circle, name, "IP · system · last seen", and the
/// remote-access buttons the device reports.
struct DeviceRow: View {
    let model: MainWindowModel
    let device: Peer

    var body: some View {
        HStack(spacing: 8) {
            DeviceLine(model: model, device: device)
            HStack(spacing: 0) {
                ForEach(model.endpoints(publicKey: device.publicKey)) { e in
                    RemoteButton(model: model, kind: e.kind, name: device.displayName, publicKey: device.publicKey,
                                 address: device.assignedIp, port: e.port, nla: e.requiresNLA, online: device.isOnline)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

struct DeviceLine: View {
    let model: MainWindowModel
    let device: Peer

    var body: some View {
        let d = model.deviceStrings
        let system = device.fingerprint?.summary.isEmpty == false ? device.fingerprint!.summary : device.deviceFamily
        let seen = device.isOnline ? nil : device.lastSeen.map { model.mac("devices.lastSeen", ["age": d.relative($0)]) }
        HStack(spacing: 10) {
            WTIconCircle(device.isOnline ? "checkmark" : "moon.zzz.fill", tint: device.isOnline ? .direct : .exitOff,
                         size: MacScale.rowIcon)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.displayName).font(.body.weight(.medium)).lineLimit(1)
                    if model.devices?.isThisMac(device) == true {
                        WTStatusCapsule(model.consoleStrings("devices.thisMac"), tint: .exit)
                    }
                }
                // The icon already says online; the subtitle may take two
                // lines instead of truncating.
                Text([d.ltr(device.assignedIp), system, seen ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(device.isOnline ? model.mac("devices.online") : model.mac("devices.offline"))
    }
}

struct DeviceContextMenu: View {
    let model: MainWindowModel
    let device: Peer

    var body: some View {
        let c = model.consoleStrings
        ForEach(model.endpoints(publicKey: device.publicKey)) { e in
            Button(model.deviceStrings.remoteTitle(e.kind)) {
                model.openRemote(e.kind, name: device.displayName, publicKey: device.publicKey,
                                 address: device.assignedIp, port: e.port, nla: e.requiresNLA)
            }
        }
        Button(model.deviceStrings("action.newWindow")) { model.hooks.openDeviceWindow(device.id) }
        Divider()
        Button(c("devices.copyIP")) { model.copy(device.assignedIp) }
        Button(c("common.openInBrowser")) { model.consoleSession().open(.device(id: device.id)) }
    }
}

/// Signed out of the console: the sign-in card (iOS section 6.3) at form
/// width, with the reason above it.
struct SignedOutPane: View {
    let model: MainWindowModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                WTIconCircle("rectangle.3.group.fill", tint: .relay, size: MacScale.cardIcon)
                Text(model.mac("devices.signedOutBanner")).font(.subheadline)
                Spacer()
            }
            .padding(14)
            .background(WTColor.surface)
            Divider()
            SignInView(session: model.consoleSession())
                .frame(maxWidth: 420)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The console pages (section 4.5): Overview, Account, Topology and Access
/// control, native, at Mac sizes.
struct ConsolePane: View {
    let model: MainWindowModel
    let item: SidebarItem

    var body: some View {
        let session = model.consoleSession()
        VStack(spacing: 0) {
            ConnectionBanner(session: session)
            Group {
                switch session.phase {
                case .starting:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .signedOut:
                    SignedOutPane(model: model)
                case .deleted(let macSignedOut):
                    DeletedView(session: session, macSignedOut: macSignedOut)
                case .signedIn:
                    Group {
                        switch item {
                        case .account: MacAccountView(model: model, session: session)
                        case .topology: TopologyPage(model: model)
                        case .access: AccessControlPage(model: model)
                        default: MacOverviewView(model: model, session: session)
                        }
                    }
                    .navigationTitle(model.mac(item.titleKey))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Grey page, white cards: the cards read as cards.
        .background(MacScale.pageBackground)
        .navigationTitle(model.mac(item.titleKey))
        .onReceive(NotificationCenter.default.publisher(for: .wantasticRefresh)) { _ in session.refresh() }
    }
}
#endif
