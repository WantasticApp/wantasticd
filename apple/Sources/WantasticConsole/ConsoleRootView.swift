import SwiftUI
import WantasticConsoleAPI
import WantasticKit

/// The sidebar's sections, the web console's order. Sections not built in
/// the app yet open their web page.
public enum ConsoleSection: String, CaseIterable, Identifiable, Sendable {
    case overview, devices, topology, exitNodes, localAccess, access, account, billing

    public var id: String { rawValue }

    public var isNative: Bool {
        switch self {
        case .overview, .devices, .account, .billing: return true
        case .topology, .exitNodes, .localAccess, .access: return false
        }
    }

    public var titleKey: String {
        switch self {
        case .overview: return "nav.overview"
        case .devices: return "nav.devices"
        case .topology: return "nav.topology"
        case .exitNodes: return "nav.exitNodes"
        case .localAccess: return "nav.localAccess"
        case .access: return "nav.access"
        case .account: return "nav.account"
        case .billing: return "nav.billing"
        }
    }

    public var symbol: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .devices: return "desktopcomputer"
        case .topology: return "point.3.connected.trianglepath.dotted"
        case .exitNodes: return "arrow.up.right.circle"
        case .localAccess: return "house"
        case .access: return "checkmark.shield"
        case .account: return "person.crop.circle"
        case .billing: return "creditcard"
        }
    }

    /// The web console page for this section ("Open in browser"). Billing
    /// has none: the app shows the plan and its status but never sends the
    /// user to the page where plans are bought (guidelines 3.1.1, 3.1.3).
    public var webPage: WebPage? {
        switch self {
        case .overview: return .dashboard
        case .devices, .exitNodes, .localAccess: return .devices
        case .topology: return .topology
        case .access: return .access
        case .account: return .accountProfile
        case .billing: return nil
        }
    }
}

// The window is AppKit-hosted SwiftUI (NSPasteboard, NSImage, WKWebView via
// NSViewRepresentable, navigationSubtitle): macOS only. The stores, session
// and strings beside it build for every platform the package declares.
#if os(macOS)

/// The console window's content: sign-in, or the sidebar and its screens.
public struct ConsoleRootView: View {
    @State private var session: ConsoleSession

    public init(session: ConsoleSession) {
        _session = State(initialValue: session)
    }

    public var body: some View {
        Group {
            switch session.phase {
            case .starting:
                ProgressView(session.strings("conn.connecting"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .signedOut:
                SignInView(session: session)
            case .signedIn:
                ConsoleSplitView(session: session)
            case .deleted(let macSignedOut):
                DeletedView(session: session, macSignedOut: macSignedOut)
            }
        }
        .environment(\.consoleStrings, session.strings)
        .environment(\.layoutDirection, session.strings.layoutDirection)
        .environment(\.locale, session.strings.locale)
        .task { await session.start() }
    }
}

struct ConsoleSplitView: View {
    let session: ConsoleSession
    @State private var selection: ConsoleSection? = .overview
    @State private var devicePath = NavigationPath()
    @Environment(\.consoleStrings) private var s

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(ConsoleSection.allCases) { section in
                    Label {
                        HStack {
                            Text(s(section.titleKey))
                            if !section.isNative {
                                Spacer()
                                Image(systemName: "arrow.up.forward.square")
                                    .foregroundStyle(.secondary)
                                    .help(s("nav.opensInBrowser"))
                                    .accessibilityLabel(s("nav.opensInBrowser"))
                            }
                        }
                    } icon: {
                        Image(systemName: section.symbol)
                    }
                    .tag(section)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210)
            .accessibilityLabel(s("window.title"))
        } detail: {
            VStack(spacing: 0) {
                ConnectionBanner(session: session)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    session.refresh()
                } label: {
                    Label(s("common.refresh"), systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .help(s("common.refresh"))

                if let page = (selection ?? .overview).webPage {
                    Button {
                        session.open(page)
                    } label: {
                        Label(s("common.openInBrowser"), systemImage: "safari")
                    }
                    .keyboardShortcut("o", modifiers: [.command, .option])
                    .help(s("common.openInBrowser"))
                }
            }
        }
        .onChange(of: selection) { devicePath = NavigationPath() }
        .onAppear(perform: takeRequestedSection)
        .onChange(of: session.requestedSection) { takeRequestedSection() }
    }

    /// Shows the section asked for from outside the window, once.
    private func takeRequestedSection() {
        guard let section = session.requestedSection else { return }
        session.requestedSection = nil
        selection = section
    }

    @ViewBuilder private var detail: some View {
        switch selection ?? .overview {
        case .overview:
            OverviewView(session: session) { peerID in
                selection = .devices
                devicePath = NavigationPath([peerID])
            }
        case .devices:
            NavigationStack(path: $devicePath) {
                DevicesView(session: session) { id in devicePath.append(id) }
                    .navigationDestination(for: String.self) { id in
                        DeviceDetailView(session: session, peerID: id)
                    }
            }
        case .account:
            AccountView(session: session)
        case .billing:
            BillingView(session: session)
        case let section:
            BrowserSectionView(session: session, section: section)
        }
    }
}

#endif

// The pieces below are plain SwiftUI and shared with the iOS screens
// (iOS/ConsoleTabRoot.swift).

/// "Connecting…", "Connection lost. Reconnecting…".
public struct ConnectionBanner: View {
    let session: ConsoleSession
    @Environment(\.consoleStrings) private var s

    public init(session: ConsoleSession) {
        self.session = session
    }

    public var body: some View {
        if let text {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(text)
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.yellow.opacity(0.18))
            .accessibilityElement(children: .combine)
        }
    }

    private var text: String? {
        switch session.connection {
        case .connecting: return s("conn.connecting")
        case .reconnecting: return s("conn.reconnecting")
        default: return nil
        }
    }
}

/// A section that is not in the app yet: it opens in the browser.
struct BrowserSectionView: View {
    let session: ConsoleSession
    let section: ConsoleSection
    @Environment(\.consoleStrings) private var s

    var body: some View {
        ContentUnavailableView {
            Label(s("browser.title", ["section": s(section.titleKey)]), systemImage: section.symbol)
        } description: {
            Text(s("browser.body"))
        } actions: {
            if let page = section.webPage {
                Button(s("common.openInBrowser")) { session.open(page) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .navigationTitle(s(section.titleKey))
    }
}

/// Shown once after the account was deleted.
public struct DeletedView: View {
    let session: ConsoleSession
    let macSignedOut: Bool
    @Environment(\.consoleStrings) private var s

    public init(session: ConsoleSession, macSignedOut: Bool) {
        self.session = session
        self.macSignedOut = macSignedOut
    }

    public var body: some View {
        ContentUnavailableView {
            Label(s("accountDelete.done"), systemImage: "checkmark.circle")
        } description: {
            VStack(spacing: 8) {
                if macSignedOut { Text(s("accountDelete.doneMac")) }
                Text(s("accountDelete.privacy"))
            }
        } actions: {
            Button(s("common.done")) { session.acknowledgeDeletion() }
                .keyboardShortcut(.defaultAction)
        }
    }
}

/// A banner over cached data: "Offline · showing data from 3 min ago".
public struct StaleBanner<Value: Sendable>: View {
    let data: Loadable<Value>
    @Environment(\.consoleStrings) private var s

    public init(data: Loadable<Value>) {
        self.data = data
    }

    public var body: some View {
        if data.fromCache, let at = data.fetchedAt {
            Label(s("conn.offlineCached", ["time": s.relative(at)]), systemImage: "wifi.slash")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if let error = data.error, data.value != nil {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
            WTGetHelpButton(s("common.getHelp"))
        }
    }
}

/// Loading, failed with nothing to show, or the content.
public struct LoadableContent<Value: Sendable, Content: View>: View {
    let data: Loadable<Value>
    let retry: () async -> Void
    @ViewBuilder let content: (Value) -> Content
    @Environment(\.consoleStrings) private var s

    public init(data: Loadable<Value>, retry: @escaping () async -> Void, @ViewBuilder content: @escaping (Value) -> Content) {
        self.data = data
        self.retry = retry
        self.content = content
    }

    public var body: some View {
        if let value = data.value {
            content(value)
        } else if let error = data.error, !data.isLoading {
            ContentUnavailableView {
                Label(s("conn.offline"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button(s("common.retry")) { Task { await retry() } }
                WTGetHelpButton(s("common.getHelp"))
            }
        } else {
            #if os(iOS)
            // iOS: placeholder rows in the shape of a list (static, no
            // shimmer), as Apple's apps show while loading; VoiceOver hears
            // "Loading".
            LoadingSkeleton(label: s("common.loading"))
            #else
            ProgressView(s("common.loading"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
    }
}

#if os(iOS)
/// Redacted placeholder rows while a console screen loads.
struct LoadingSkeleton: View {
    let label: String

    var body: some View {
        List {
            Section {
                ForEach(0..<3, id: \.self) { _ in
                    LabeledContent("Placeholder title", value: "Value 000")
                }
            }
            Section {
                ForEach(0..<4, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Placeholder row title").font(.headline)
                        Text("Placeholder subtitle text").font(.subheadline)
                    }
                }
            }
        }
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityIdentifier("loadingSkeleton")
    }
}
#endif

/// A write action (rename, remove, notes, alert, ping, delete account):
/// disabled while the console is offline, with the reason as its tooltip.
struct NeedsConnection: ViewModifier {
    let session: ConsoleSession
    @Environment(\.consoleStrings) private var s

    func body(content: Content) -> some View {
        content
            .disabled(!session.canWrite)
            .help(session.canWrite ? "" : s("conn.offlineWrites"))
    }
}

extension View {
    func needsConnection(_ session: ConsoleSession) -> some View {
        modifier(NeedsConnection(session: session))
    }
}

/// "● Online" / "○ Offline 3 h": a symbol and text, never colour alone.
struct PresenceLabel: View {
    let online: Bool
    let lastSeen: Date?
    @Environment(\.consoleStrings) private var s

    var body: some View {
        Label {
            Text(s.presence(online: online, lastSeen: lastSeen))
        } icon: {
            Image(systemName: online ? "circle.fill" : "circle")
                .foregroundStyle(online ? Color.green : Color.secondary)
                .imageScale(.small)
        }
    }
}
