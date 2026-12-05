// AppKit: the Mac's menu-bar tray only. The pure parts of this module
// (derivations, strings, data declaration) also build for iOS.
#if os(macOS)
import AppKit
import Observation
import WantasticControl
import WantasticKit

/// The menu-bar tray: an NSStatusItem and its NSMenu, ported row for row
/// from the Go tray's macOS layout (pkg/runner/tray.go and the tray_*.go
/// files). Every row's text comes from the pure derivations (deriveTrayView,
/// deriveExitMenu, deriveLocalAccess, deriveAccountMenu); this class builds
/// the rows, applies those values and runs the clicks through the
/// TunnelController.
@MainActor
public final class TrayMenu: NSObject, NSMenuDelegate {
    public let controller: TunnelController
    private let s: TrayStrings
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    // The client's license and public source, shown under More › About.
    static let projectLicense = "MIT"
    static let projectSourceURL = "https://github.com/ispapp/wantasticd"
    static let projectLicenseURL = projectSourceURL + "/blob/main/LICENSE"
    static let consoleURL = "https://console.wantastic.app"

    /// How often peers are pinged while the menu is open; nothing is pinged
    /// while it is closed.
    static let livePingEvery: Duration = .seconds(3)
    /// How long a gateway miss streak stays meaningful: a few live-ping
    /// periods. With no newer probe the streak is dropped and the core's hub
    /// handshake facts alone decide the state.
    static let gatewayMissTTL: TimeInterval = 4 * 3

    // Root rows, in menu order.
    private let toggle = NSMenuItem()
    private let toggleView = TrayRowView()
    private let exitRoot = NSMenuItem()
    private let address = NSMenuItem()
    private let addressView = TrayRowView()
    private let latencyItem = NSMenuItem()
    private let latencyView = TrayRowView()
    private let traffic = NSMenuItem()
    private let trafficView = TrayRowView()
    private let loginQR = NSMenuItem()
    private let loginQRView = TrayRowView()
    private let login = NSMenuItem()
    private let offer = NSMenuItem()
    private let offerView = TrayRowView()
    private let local = NSMenuItem()
    private let localView = TrayRowView()
    private let accountRoot = NSMenuItem()
    private let peersRoot = NSMenuItem()
    private let ping = NSMenuItem()
    private let pingView = TrayRowView()
    private let pingResult = NSMenuItem()
    private let pingResultView = TrayRowView()
    private let moreRoot = NSMenuItem()
    private let quit = NSMenuItem()
    private let statsSeparator = NSMenuItem.separator()
    private let controlsSeparator = NSMenuItem.separator()
    private let peersSeparator = NSMenuItem.separator()
    private let moreSeparator = NSMenuItem.separator()

    // Exit node submenu: "Don't use an exit node", then the candidates.
    private let exitMenu = NSMenu()
    private let none = NSMenuItem()
    private let noneView = TrayRowView()
    private var exitRows: [(item: NSMenuItem, view: TrayRowView)] = []
    private var exitItems: [ExitMenuItem] = []
    private var exitPending: [Int: String] = [:]
    private var offerPending = ""
    private var nonePending = ""
    private var offering = false
    private var exitAccent: Bool?

    // Account submenu: the single-account line, Add, its QR, then the rows.
    private let accountMenu = NSMenu()
    private let accountSingle = NSMenuItem()
    private let accountAdd = NSMenuItem()
    private let accountAddView = TrayRowView()
    private let accountQR = NSMenuItem()
    private let accountQRView = TrayRowView()
    private var accountRows: [(item: NSMenuItem, view: TrayRowView)] = []
    private var accountState = AccountMenuState(header: "", singleShown: true, rows: [], claimURL: "")
    private var accountPending: [String: String] = [:]
    private var accountArmed: [String: Date] = [:]
    private var claimURL = ""
    private var accountQRFor = ""
    private var accountsReadAt = Date.distantPast

    // Peers submenu.
    private let peersMenu = NSMenu()
    private let peersEmpty = NSMenuItem()
    private var peerRows: [PeerRow] = []

    // More submenu.
    private let moreMenu = NSMenu()
    private let details = NSMenuItem()
    private let detailsView = TrayRowView()
    private let serverCopy = NSMenuItem()
    private let keyCopy = NSMenuItem()
    private let diagCopy = NSMenuItem()
    private var copyingDiagnostics = false
    private let firewallNotice = NSMenuItem()
    private let nativeConsole = NSMenuItem()

    /// A device's quick actions in its Peers submenu (Screen Share, Remote
    /// Desktop, SSH, its page), from the app: only the kinds the device
    /// reports, each with whether this Mac can reach it now.
    public var quickActions: ((_ entry: PeerMenuEntry) -> [TrayQuickAction])?
    /// Opens the native console window ("Open Wantastic…"); set by the app.
    /// While nil the item is hidden.
    public var openConsoleWindow: (() -> Void)? {
        didSet { nativeConsole.isHidden = openConsoleWindow == nil }
    }
    /// About › "Delete account…": set by the app to open the native
    /// console's Account page when it is signed in. Returns false (or is
    /// nil) when it is not, and the web console's account page opens.
    public var openAccountDeletion: (() -> Bool)?
    /// The active account's display name from the app (the console's name
    /// for "Account 1"); nil keeps the core's name.
    public var activeAccountName: (() -> String?)?
    /// The web console's account page, where the account can be deleted.
    static let accountPageURL = consoleURL + "/accounts/profile"
    private let version = NSMenuItem()

    // Live state.
    private var lastState: TrayState?
    private var gateway = ""
    private var gwLatency = GatewayLatency()
    private var gwLatencyAt = Date.distantPast
    private var latency: [String: PingResult] = [:]
    private var publicIP = PublicIPCache()
    private var addressIP = ""
    private var loginURL = ""
    private var loginQRFor = ""
    /// The connection row's title while a connect or disconnect runs.
    private var toggling = ""
    private var notice = TrayNotice()
    private var localOn = false
    private var localPending = ""
    private var pinging = false
    private var manualQueued = false
    private var liveTask: Task<Void, Never>?
    private var syncTimer: Timer?
    private var openMenus = 0
    private var views: [TrayRowView] = []
    private var declarationWindow: DataDeclarationWindow?

    public init(controller: TunnelController, strings: TrayStrings = .current) {
        self.controller = controller
        self.s = strings
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        build()
    }

    /// Loads the tunnel, starts polling and keeps the menu in step with it.
    public func start() {
        observe()
        Task {
            await controller.load()
            controller.startPolling()
            render()
        }
    }

    // MARK: Building

    private func build() {
        statusItem.button?.image = trayIcon(.daemonDown)
        statusItem.button?.toolTip = "Wantastic"
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu

        // Keep the connection and exit controls together above the stats.
        row(toggle, toggleView, s("toggle.connect"), tip: s("toggle.tooltip"), in: menu, action: #selector(toggleTunnel))
        toggleView.isSwitch = true
        toggleView.style = .hero
        native(exitRoot, s("exit.off"), tip: s("exit.root.tooltip"), in: menu)
        exitRoot.submenu = exitMenu
        // "Open Wantastic": the main window, right under the connection
        // controls (⌘O while the menu is open). Hidden until the app sets
        // `openConsoleWindow`.
        native(nativeConsole, s("console.native"), tip: s("console.native.tooltip"), in: menu,
               action: #selector(openNativeConsole))
        nativeConsole.keyEquivalent = "o"
        nativeConsole.keyEquivalentModifierMask = [.command]
        rootSymbol(nativeConsole, "macwindow")
        nativeConsole.isHidden = openConsoleWindow == nil
        menu.addItem(statsSeparator)
        row(address, addressView, s("addr.empty"), tip: s("address.tooltip"), in: menu, action: #selector(copyAddress))
        addressView.style = .address
        row(latencyItem, latencyView, s("latency.empty"), tip: s("latency.tooltip"), in: menu)
        latencyView.style = .latency
        latencyItem.isEnabled = false
        row(traffic, trafficView, s("traffic.empty"), tip: s("traffic.tooltip"), in: menu)
        trafficView.style = .traffic
        traffic.isEnabled = false
        // Not signed in: a card with a QR code to scan with a phone, then the
        // link that opens the same page here as the row's action. The card
        // is not an action itself: no highlight, no tooltip.
        row(loginQR, loginQRView, s("login.card.title"), tip: "", in: menu)
        loginQRView.style = .signIn
        loginQRView.statusText = s("login.card.subtitle")
        loginQR.isEnabled = false
        loginQR.isHidden = true
        native(login, s("login.browser"), tip: s("login.browser.tooltip"), in: menu, action: #selector(openLogin))
        rootSymbol(login, "arrow.up.right.square")
        login.isHidden = true

        // Controls: exit-node sharing and local access, as switches.
        menu.addItem(controlsSeparator)
        row(offer, offerView, s("exit.offer.title"), tip: "", in: menu, action: #selector(toggleOffer))
        offerView.isSwitch = true
        offerView.leadingSymbol = "rectangle.portrait.and.arrow.right"
        row(local, localView, s("local.title"), tip: s("local.tooltip"), in: menu, action: #selector(toggleLocal))
        localView.isSwitch = true
        localView.leadingSymbol = "point.3.connected.trianglepath.dotted"
        native(accountRoot, s("account.title"), tip: s("account.tooltip"), in: menu)
        accountRoot.submenu = accountMenu
        rootSymbol(accountRoot, "person.crop.circle")

        // Peers and their latency.
        menu.addItem(peersSeparator)
        native(peersRoot, s("peers.empty"), tip: s("peers.tooltip"), in: menu)
        peersRoot.submenu = peersMenu
        rootSymbol(peersRoot, "person.2")
        row(ping, pingView, s("ping.title"), tip: s("ping.tooltip"), in: menu, action: #selector(pingClicked))
        pingView.leadingSymbol = "scope"
        // The ping result row is permanent, with an idle placeholder, so the
        // menu keeps the same height across every state and action.
        row(pingResult, pingResultView, s("ping.idle"), tip: "", in: menu)
        pingResultView.style = .pingResult
        pingResult.isEnabled = false

        // More: service details and shortcuts.
        menu.addItem(moreSeparator)
        native(moreRoot, s("more"), tip: s("more.tooltip"), in: menu)
        moreRoot.submenu = moreMenu
        rootSymbol(moreRoot, "ellipsis.circle")
        // Owner rule: help is always one click away.
        let help = NSMenuItem()
        native(help, s("help.get"), tip: s("help.tooltip"), in: menu, action: #selector(openHelp))
        rootSymbol(help, "questionmark.circle")
        native(quit, s("menu.quit"), tip: s("menu.quit.tooltip"), in: menu, action: #selector(quitClicked))
        rootSymbol(quit, "power")

        buildExitMenu()
        buildAccountMenu()
        buildPeersMenu()
        buildMoreMenu()
        sizeRows()
        setExitSymbol(active: false)
    }

    private func buildExitMenu() {
        exitMenu.autoenablesItems = false
        exitMenu.delegate = self
        row(none, noneView, s("exit.none"), tip: s("exit.none.tooltip"), in: exitMenu, action: #selector(comeBackClicked))
        noneView.checked = true
    }

    private func buildAccountMenu() {
        accountMenu.autoenablesItems = false
        accountMenu.delegate = self
        native(accountSingle, s("account.single"), tip: "", in: accountMenu)
        accountSingle.isEnabled = false
        row(accountAdd, accountAddView, s("account.add"), tip: s("account.add.tooltip"), in: accountMenu,
            action: #selector(addAccountClicked))
        row(accountQR, accountQRView, s("account.qr"), tip: s("account.qr.tooltip"), in: accountMenu,
            action: #selector(openAccountClaim))
        accountQR.isHidden = true
    }

    private func buildPeersMenu() {
        peersMenu.autoenablesItems = false
        native(peersEmpty, s("peers.none"), tip: s("peers.none"), in: peersMenu)
        peersEmpty.isEnabled = false
    }

    private func buildMoreMenu() {
        moreMenu.autoenablesItems = false
        row(details, detailsView, s("details.placeholder"), tip: "", in: moreMenu)
        details.isEnabled = false
        detailsView.tabular = true
        detailsView.reserveState = true
        native(serverCopy, "", tip: "", in: moreMenu, action: #selector(copyValue(_:)))
        native(keyCopy, "", tip: "", in: moreMenu, action: #selector(copyValue(_:)))
        setCopy(serverCopy, s("copy.server"), "")
        setCopy(keyCopy, s("copy.pubkey"), "")
        // Support data from inside the extension, whose log the user cannot
        // reach: the core's last log lines and per-peer P2P state.
        native(diagCopy, s("diag.copy"), tip: s("diag.copy.tooltip"), in: moreMenu,
               action: #selector(copyDiagnostics))
        // Shown while the firewall's stealth mode is on (refreshed when the
        // menu opens): pings to this Mac then get no reply.
        native(firewallNotice, s("firewall.stealth"), tip: s("firewall.stealth.tooltip"), in: moreMenu)
        firewallNotice.isEnabled = false
        firewallNotice.isHidden = true
        // "Open console" stays the browser; the native window is "Open
        // Wantastic" at the top of the menu.
        native(NSMenuItem(), s("console"), tip: s("console.tooltip", Self.consoleURL), in: moreMenu,
               action: #selector(openConsole))
        // "Show service log" has no file to open in the sandbox; the Go tray
        // hides it the same way when it has no log path.
        native(version, s("version", appVersion), tip: s("version.tooltip"), in: moreMenu)
        version.isEnabled = false
        let about = NSMenuItem()
        native(about, s("about"), tip: s("about.tooltip"), in: moreMenu)
        let aboutMenu = NSMenu()
        aboutMenu.autoenablesItems = false
        native(NSMenuItem(), s("about.license", Self.projectLicense), tip: s("about.license.tooltip"), in: aboutMenu,
               action: #selector(openLicense))
        native(NSMenuItem(), s("about.source"), tip: s("about.source.tooltip", Self.projectSourceURL), in: aboutMenu,
               action: #selector(openSource))
        // The data declaration accepted on first launch, to read again.
        native(NSMenuItem(), s("consent.menu"), tip: "", in: aboutMenu, action: #selector(showDataDeclaration))
        // Guideline 5.1.1(i) and (v): the policy, the terms and account
        // deletion are reachable from inside the app.
        aboutMenu.addItem(.separator())
        native(NSMenuItem(), s("about.privacy"), tip: s("about.privacy.tooltip", DataDeclaration.privacyPolicyURL.absoluteString),
               in: aboutMenu, action: #selector(openPrivacyPolicy))
        native(NSMenuItem(), s("about.terms"), tip: s("about.terms.tooltip", DataDeclaration.termsURL.absoluteString),
               in: aboutMenu, action: #selector(openTerms))
        native(NSMenuItem(), s("about.delete"), tip: s("about.delete.tooltip"), in: aboutMenu,
               action: #selector(deleteAccount))
        about.submenu = aboutMenu
    }

    /// Sizes each live row up front for the widest value it will show.
    private func sizeRows() {
        toggleView.reserveWidth(for: [s("toggle.disconnect"), s("toggle.connecting"), s("toggle.disconnecting")])
        addressView.reserveWidth(for: [s("addr", "255.255.255.255")])
        latencyView.reserveWidth(for: [s("latency.row", s("latency.ms", 9999.0)), s("latency.row", s("latency.noreply"))])
        let wide = trayBytes(1023 << 30)
        trafficView.reserveWidth(for: [s("traffic", wide, wide)])
        pingView.reserveWidth(for: [s("ping.running")])
        pingResultView.reserveWidth(for: [s("ping.summary", 99, 99, 999.0) + " · 00:00:00",
                                          s("ping.none", 99) + " · 00:00:00"])
        let server = s("details.server", "255.255.255.255:65535")
        detailsView.reserveWidth(for: [s("details.up", "99d23h") + " · " + server,
                                       s("details.handshake.ago", "99d23h") + " · " + server,
                                       s("details.handshake.never") + " · " + server])
    }

    /// Adds a drawn row: it stays open on click and shows view.text.
    private func row(_ item: NSMenuItem, _ view: TrayRowView, _ text: String, tip: String, in menu: NSMenu,
                     action: Selector? = nil) {
        item.title = text
        item.toolTip = tip.isEmpty ? nil : tip
        item.target = self
        item.action = action
        item.view = view
        menu.addItem(item)
        view.rootMenu = self.menu
        view.text = text
        views.append(view)
        view.sync()
    }

    /// Adds a native row (submenu roots, links and copy rows).
    private func native(_ item: NSMenuItem, _ title: String, tip: String, in menu: NSMenu, action: Selector? = nil) {
        item.title = title
        item.toolTip = tip.isEmpty ? nil : tip
        if let action {
            item.target = self
            item.action = action
        }
        menu.addItem(item)
    }

    /// Fills the root menu's icon column of a native row.
    private func rootSymbol(_ item: NSMenuItem, _ name: String, size: CGFloat = RowMetrics.rootIconSize,
                            accent: Bool = false) {
        item.offStateImage = menuSymbol(name, size: size, tint: accent ? .systemBlue : .labelColor)
    }

    private func setExitSymbol(active: Bool) {
        guard exitAccent != active else { return }
        exitAccent = active
        rootSymbol(exitRoot, "globe", size: 14, accent: active)
    }

    private func setTitle(_ item: NSMenuItem, _ title: String) {
        if item.title != title { item.title = title }
    }

    private func setTip(_ item: NSMenuItem, _ tip: String) {
        let t: String? = tip.isEmpty ? nil : tip
        if item.toolTip != t { item.toolTip = t }
    }

    private func setEnabled(_ item: NSMenuItem, _ on: Bool) {
        if item.isEnabled != on {
            item.isEnabled = on
            (item.view as? TrayRowView)?.sync()
        }
    }

    private func setHidden(_ item: NSMenuItem, _ hidden: Bool) {
        if item.isHidden != hidden { item.isHidden = hidden }
    }

    /// A copy row: "<label>  <value>", copied on click; with no value it reads
    /// "<label>  —" and is disabled.
    private func setCopy(_ item: NSMenuItem, _ label: String, _ value: String) {
        item.representedObject = value
        setTitle(item, label + "  " + (value.isEmpty ? "—" : value))
        setTip(item, value.isEmpty ? "" : s("copy.tooltip", value))
        setEnabled(item, !value.isEmpty)
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    // MARK: Refresh

    /// Re-renders whenever the controller's status, tunnel state or accounts
    /// change.
    private func observe() {
        withObservationTracking {
            _ = controller.status
            _ = controller.tunnelStatus
            _ = controller.accounts
            _ = controller.loadError
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.render()
                self?.observe()
            }
        }
    }

    /// Applies the controller's last status to every row.
    private func render() {
        let st = controller.status
        let now = Date()
        gateway = st?.gateway ?? ""
        // Misses only count while probes keep coming (menu open); otherwise
        // the core's handshake facts alone decide, so an old miss streak
        // can't pin the icon.
        var lat = gwLatency
        if now.timeIntervalSince(gwLatencyAt) > Self.gatewayMissTTL { lat.misses = 0 }
        var v = deriveTrayView(st, lat, s)
        if !tunnelUp(v.state) { gwLatency = GatewayLatency() } // a fresh tunnel starts unmeasured

        if v.state != lastState {
            statusItem.button?.image = trayIcon(v.state)
            lastState = v.state
        }
        if statusItem.button?.toolTip != v.tooltip { statusItem.button?.toolTip = v.tooltip }
        let online = v.state == .connected || v.state == .exitActive ? st : nil
        addressIP = publicIP.refresh(online, now: now, probe: controller.isMenuOpen) { [weak self] in self?.render() }
        if !addressIP.isEmpty { v.address = s("addr", addressIP) }
        addressView.text = v.address
        trafficView.text = v.traffic
        latencyView.text = v.latency
        detailsView.text = v.details.isEmpty ? s("details.placeholder") : v.details
        setCopy(serverCopy, s("copy.server"), st?.serverEndpoint ?? "")
        setCopy(keyCopy, s("copy.pubkey"), st?.pubKey ?? "")

        loginURL = v.loginURL
        if !v.loginURL.isEmpty && v.loginURL != loginQRFor, let image = loginQRImage(v.loginURL) {
            loginQRFor = v.loginURL
            loginQRView.image = image
        }
        applyRootRows(v)

        // While the extension runs (or starts) the switch is Disconnect, even
        // when the core does not answer: a coreless or wedged tunnel must
        // still be stoppable from the menu.
        let toggleTitle = vpnRunning ? s("toggle.disconnect") : v.toggleTitle
        toggleView.text = toggling.isEmpty ? (tunnelAction.isEmpty ? toggleTitle : tunnelAction) : toggling
        toggleView.checked = tunnelUp(v.state) || vpnRunning
        // Signed out there is nothing to connect: the card is only a header.
        toggleView.showsToggle = trayHeaderShowsToggle(v)
        setEnabled(toggle, toggleView.showsToggle && (v.toggleEnabled || vpnRunning || controller.loadError != nil))
        setTitle(peersRoot, v.peersTitle)
        setEnabled(ping, tunnelUp(v.state) && !manualQueued)

        syncPeers(st.map { buildPeerMenuEntries($0.peers, latency: latency, now: now, s) } ?? [])
        applyExit(withExitLatency(deriveExitMenu(st, tunnelRunning: controller.tunnelStatus.isUp, s), latency, s))
        setExitSymbol(active: v.state == .exitActive)
        applyLocal(st)
        if let st, st.claim == nil { refreshAccounts(force: false) }
        applyAccounts()

        let (target, targetIP) = pendingExitTarget()
        var (hero, tone) = trayHeroStatus(v, st, tunnelAction: toggling.isEmpty ? tunnelAction : toggling,
                                         exitTarget: target, exitIP: targetIP, s)
        if tone == .connected { hero = trayConnectionTime(hero, st, now: now) }
        // No VPN configuration (declined, or it failed to load or save):
        // say why and how to get it, not "daemon not running".
        var hint: String?
        if let why = controller.loadError, st == nil {
            (hero, tone) = (clip("⚠ " + why, TrayNotice.maxLength), .disconnected)
            hint = s("details.allow.vpn")
            detailsView.text = s("details.allow.vpn")
        }
        let error = notice.errorText(now: now)
        if !error.isEmpty { (hero, tone) = (error, .disconnected) }
        toggleView.statusText = hero
        toggleView.statusTone = tone
        toggleView.tip = error.isEmpty ? hint : notice.text

        var ver = s("version", appVersion)
        if let st, !st.version.isEmpty, st.version != appVersion { ver += s("version.service", st.version) }
        setTitle(version, ver)
    }

    /// Shows the root rows v calls for (trayRootRows) and hides the rest.
    /// Signed out, an Arabic menu runs right to left; signed in it keeps its
    /// left-to-right layout.
    private func applyRootRows(_ v: TrayView) {
        let shown = Set(trayRootRows(v))
        let items: [(TrayRootRow, NSMenuItem)] = [
            (.header, toggle), (.exitNode, exitRoot), (.statsSeparator, statsSeparator), (.address, address),
            (.latency, latencyItem), (.traffic, traffic), (.signInCard, loginQR), (.loginBrowser, login),
            (.controlsSeparator, controlsSeparator), (.exitOffer, offer), (.localNetwork, local),
            (.account, accountRoot), (.peersSeparator, peersSeparator), (.peers, peersRoot), (.ping, ping),
            (.pingResult, pingResult), (.moreSeparator, moreSeparator), (.more, moreRoot), (.quit, quit),
        ]
        for (r, item) in items {
            // The card shows once its QR code is drawn.
            let ready = r != .signInCard || loginQRView.image != nil
            setHidden(item, !(shown.contains(r) && ready))
        }
        let rtl = traySignedOut(v) && s.language == "ar"
        let direction: NSUserInterfaceLayoutDirection = rtl ? .rightToLeft : .leftToRight
        if menu.userInterfaceLayoutDirection != direction { menu.userInterfaceLayoutDirection = direction }
        toggleView.rightToLeft = rtl
        loginQRView.rightToLeft = rtl
    }

    /// The extension is running or starting, whatever the core reports.
    private var vpnRunning: Bool {
        controller.tunnelStatus.isUp || controller.tunnelStatus == .connecting
    }

    /// The system's own progress while the extension starts or stops.
    private var tunnelAction: String {
        switch controller.tunnelStatus {
        case .connecting: return s("toggle.connecting")
        case .disconnecting: return s("toggle.disconnecting")
        default: return ""
        }
    }

    // MARK: Peers

    private struct PeerRow {
        let item: NSMenuItem
        let detail: TrayRowView
        let vpnIP: NSMenuItem
        let publicIP: NSMenuItem
        var entry: PeerMenuEntry?
    }
    /// The quick-action items currently in each peer submenu.
    private var actionItems: [ObjectIdentifier: [NSMenuItem]] = [:]
    private var actionHandlers: [NSMenuItem: () -> Void] = [:]

    private func syncPeers(_ entries: [PeerMenuEntry]) {
        setHidden(peersEmpty, !entries.isEmpty)
        while peerRows.count < entries.count {
            let item = NSMenuItem()
            native(item, "", tip: "", in: peersMenu)
            let sub = NSMenu()
            sub.autoenablesItems = false
            // The detail line ticks every refresh (handshake age, traffic): a
            // drawn row, so the open submenu redraws only that line.
            let detailItem = NSMenuItem()
            let detail = TrayRowView()
            row(detailItem, detail, "", tip: "", in: sub)
            detailItem.isEnabled = false
            detail.tabular = true
            detail.reserveState = true
            let wide = trayBytes(1023 << 30)
            detail.reserveWidth(for: [s("handshake.ago", "99d23h") + " · ↓ " + wide + " ↑ " + wide])
            let vpn = NSMenuItem()
            let pub = NSMenuItem()
            native(vpn, "", tip: "", in: sub, action: #selector(copyValue(_:)))
            native(pub, "", tip: "", in: sub, action: #selector(copyValue(_:)))
            item.submenu = sub
            sub.delegate = self
            peerRows.append(PeerRow(item: item, detail: detail, vpnIP: vpn, publicIP: pub))
        }
        for (i, r) in peerRows.enumerated() {
            guard i < entries.count else {
                setCopy(r.vpnIP, s("copy.vpnip"), "")
                setCopy(r.publicIP, s("copy.publicip"), "")
                setHidden(r.item, true)
                continue
            }
            let e = entries[i]
            peerRows[i].entry = e
            setTitle(r.item, e.title)
            setTip(r.item, e.tooltip)
            r.detail.text = e.detail
            setCopy(r.vpnIP, s("copy.vpnip"), e.vpnIP)
            setCopy(r.publicIP, s("copy.publicip"), e.publicIP)
            setHidden(r.item, false)
        }
    }

    // MARK: Exit node

    /// base plus the running action's progress, if any.
    private func pendingTitle(_ base: String, _ pending: String?) -> String {
        guard let pending, !pending.isEmpty else { return base }
        return base + " · " + pending
    }

    private func applyExit(_ m: ExitMenuState) {
        offering = m.offerChecked
        setTitle(exitRoot, m.header)
        offerView.text = pendingTitle(m.offerTitle, offerPending)
        offerView.tip = m.offerTooltip.isEmpty ? nil : m.offerTooltip
        offerView.checked = m.offerChecked
        setEnabled(offer, m.offerEnabled)
        setTip(exitRoot, m.useTooltip)
        setEnabled(exitRoot, m.useEnabled)
        noneView.text = pendingTitle(s("exit.none"), nonePending)
        noneView.checked = m.noneChecked
        setEnabled(none, m.noneEnabled)

        while exitRows.count < m.items.count {
            let item = NSMenuItem()
            let view = TrayRowView()
            row(item, view, "", tip: "", in: exitMenu, action: #selector(exitClicked(_:)))
            item.tag = exitRows.count
            exitRows.append((item, view))
        }
        exitItems = m.items
        for (i, r) in exitRows.enumerated() {
            guard i < m.items.count else {
                setHidden(r.item, true)
                continue
            }
            let e = m.items[i]
            r.view.text = pendingTitle(e.title, exitPending[i])
            r.view.tip = e.tooltip
            r.view.checked = e.checked
            setEnabled(r.item, e.enabled)
            setHidden(r.item, false)
        }
    }

    /// The exit node picked in the menu while the core switches to it, so
    /// the primary control shows progress at once.
    private func pendingExitTarget() -> (String, String) {
        for (i, _) in exitPending.sorted(by: { $0.key < $1.key }) where i < exitItems.count {
            return (exitItems[i].name, exitItems[i].ip)
        }
        return ("", "")
    }

    @objc private func toggleOffer() {
        guard offerPending.isEmpty else { return }
        let on = !offering
        offerPending = on ? s("exit.offer.pending.on") : s("exit.offer.pending.off")
        render()
        Task {
            do {
                let n = try await controller.setExitOffer(on)
                notice.report(okText: on ? s("exit.offer.on.ok") : s("exit.offer.off.ok"), notice: n, error: nil)
            } catch {
                notice.report(okText: "", notice: "", error: error.localizedDescription)
            }
            offerPending = ""
            await controller.refresh()
            render()
        }
    }

    @objc private func comeBackClicked() {
        guard nonePending.isEmpty else { return }
        nonePending = s("exit.none.pending")
        render()
        Task {
            do {
                let n = try await controller.comeBack()
                notice.report(okText: s("exit.none.ok"), notice: n, error: nil)
            } catch {
                notice.report(okText: "", notice: "", error: error.localizedDescription)
            }
            nonePending = ""
            await controller.refresh()
            render()
        }
    }

    @objc private func exitClicked(_ sender: NSMenuItem) {
        let i = sender.tag
        guard i < exitItems.count, exitPending[i] == nil else { return }
        let target = exitItems[i]
        guard !target.ip.isEmpty else { return }
        exitPending[i] = s("exit.use.pending")
        render()
        Task {
            do {
                // A few seconds' wait lets the menu report "active" instead
                // of "pending" when a direct path is already up.
                let n = try await controller.jumpTo(ip: target.ip, waitMs: 5000)
                notice.report(okText: s("exit.use.ok", firstNonEmpty(target.name, target.ip)), notice: n, error: nil)
            } catch {
                notice.report(okText: "", notice: "", error: error.localizedDescription)
            }
            exitPending[i] = nil
            await controller.refresh()
            render()
        }
    }

    // MARK: Local access

    private func applyLocal(_ st: StatusResponse?) {
        let r = deriveLocalAccess(st, on: localOn, pending: localPending,
                                  tunnelRunning: controller.tunnelStatus.isUp, s)
        localOn = r.checked
        localView.text = r.title
        localView.checked = r.checked
        localView.tip = r.tooltip
        setEnabled(local, r.enabled)
    }

    @objc private func toggleLocal() {
        guard localPending.isEmpty else { return }
        let on = !localOn
        localPending = on ? s("local.pending.on") : s("local.pending.off")
        render()
        Task {
            do {
                let n = try await controller.setLocalAccess(on)
                localOn = on
                notice.report(okText: on ? s("local.on.ok") : s("local.off.ok"), notice: n, error: nil)
            } catch {
                notice.report(okText: "", notice: "", error: error.localizedDescription)
            }
            localPending = ""
            render()
        }
    }

    // MARK: Accounts

    /// Re-reads the account list when due; force reads now (menu open).
    private func refreshAccounts(force: Bool) {
        let now = Date()
        guard force || controller.isMenuOpen || now.timeIntervalSince(accountsReadAt) >= trayAccountsEvery else { return }
        guard now.timeIntervalSince(accountsReadAt) >= 1 else { return } // one read per poll at most
        accountsReadAt = now
        Task { _ = try? await controller.listAccounts() }
    }

    private func applyAccounts() {
        let armed = Set(accountArmed.filter { Date().timeIntervalSince($0.value) < trayRemoveConfirm }.keys)
        let m = deriveAccountMenu(controller.accounts, pending: accountPending, armed: armed, claimURL: claimURL,
                                  activeName: activeAccountName?(), s)
        accountState = m
        setTitle(accountRoot, m.header)
        // The QR goes once its account is claimed.
        if claimURL != m.claimURL {
            claimURL = m.claimURL
            if claimURL.isEmpty { setHidden(accountQR, true) }
        }
        setHidden(accountSingle, !m.singleShown)
        while accountRows.count < m.rows.count {
            let item = NSMenuItem()
            let view = TrayRowView()
            row(item, view, "", tip: "", in: accountMenu, action: #selector(accountClicked(_:)))
            item.tag = accountRows.count
            let index = accountRows.count
            view.onTrash = { [weak self] in self?.trashClicked(index) }
            accountRows.append((item, view))
        }
        for (i, r) in accountRows.enumerated() {
            guard i < m.rows.count else {
                r.view.trash = .hidden
                setHidden(r.item, true)
                continue
            }
            let a = m.rows[i]
            r.view.text = a.title
            r.view.checked = a.checked
            r.view.tip = a.tooltip
            r.view.trash = a.trash
            setHidden(r.item, false)
        }
    }

    /// Puts link's QR code in the submenu.
    private func showClaim(_ link: String) {
        claimURL = link
        guard !link.isEmpty else {
            setHidden(accountQR, true)
            return
        }
        if link != accountQRFor, let image = loginQRImage(link) {
            accountQRFor = link
            accountQRView.image = image
        }
        setHidden(accountQR, false)
    }

    @objc private func addAccountClicked() {
        guard accountAddView.text == s("account.add") else { return }
        accountAddView.text = s("account.adding")
        Task {
            do {
                let resp = try await controller.addAccount()
                if let added = resp.added {
                    showClaim(added.claimURL)
                    notice.report(okText: "", notice: s("account.scan.notice"), error: nil)
                }
            } catch {
                notice.report(okText: "", notice: "", error: error.localizedDescription)
            }
            accountAddView.text = s("account.add")
            render()
        }
    }

    @objc private func accountClicked(_ sender: NSMenuItem) {
        let i = sender.tag
        guard i < accountState.rows.count else { return }
        let a = accountState.rows[i]
        guard (accountPending[a.id] ?? "").isEmpty else { return }
        if !a.claimURL.isEmpty {
            showClaim(a.claimURL)
            return
        }
        accountPending[a.id] = s("account.switching")
        render()
        Task {
            do {
                let resp = try await controller.useAccount(id: a.id)
                notice.report(okText: "", notice: resp.notice, error: nil)
            } catch {
                notice.report(okText: "", notice: "", error: error.localizedDescription)
            }
            // The core reconnects on the other account; give it a moment
            // before the row stops saying "switching…".
            try? await Task.sleep(for: .seconds(3))
            accountPending[a.id] = nil
            accountsReadAt = .distantPast
            render()
        }
    }

    /// A click on an account's bin: the first arms it, a second one within
    /// trayRemoveConfirm removes the account from this device.
    private func trashClicked(_ index: Int) {
        guard index < accountState.rows.count else { return }
        let id = accountState.rows[index].id
        guard (accountPending[id] ?? "").isEmpty else { return }
        if let at = accountArmed[id], Date().timeIntervalSince(at) < trayRemoveConfirm {
            accountArmed[id] = nil
            accountPending[id] = s("account.removing")
            render()
            Task {
                do {
                    let resp = try await controller.removeAccount(id: id)
                    notice.report(okText: "", notice: resp.notice, error: nil)
                } catch {
                    notice.report(okText: "", notice: "", error: error.localizedDescription)
                }
                accountPending[id] = nil
                accountsReadAt = .distantPast
                render()
            }
            return
        }
        let at = Date()
        accountArmed[id] = at
        render()
        Task {
            try? await Task.sleep(for: .seconds(trayRemoveConfirm))
            if accountArmed[id] == at {
                accountArmed[id] = nil
                render()
            }
        }
    }

    @objc private func openAccountClaim() {
        open(claimURL)
    }

    // MARK: Connection, ping and links

    @objc private func toggleTunnel() {
        guard toggling.isEmpty else { return }
        // Decided by the VPN's own state, not the core's last answer, so a
        // tunnel whose core is gone or silent can still be stopped.
        let disconnect = vpnRunning
        toggling = disconnect ? s("toggle.disconnecting") : s("toggle.connecting")
        render()
        Task {
            if disconnect {
                controller.disconnect()
                notice.report(okText: s("notice.disconnected"), notice: "", error: nil)
            } else {
                do {
                    let n = try await controller.connect()
                    notice.report(okText: s("notice.connected"), notice: n, error: nil)
                } catch {
                    notice.report(okText: "", notice: "", error: error.localizedDescription)
                }
            }
            toggling = ""
            await controller.refresh()
            render()
        }
    }

    @objc private func pingClicked() {
        Task { await pingAll(manual: true) }
    }

    /// Measures every peer. A click sends three probes each and says so in
    /// the row; the live pings while the menu is open send one and only
    /// update the results. A click waits for a live ping already running; a
    /// live ping skips while anything runs.
    private func pingAll(manual: Bool) async {
        if manual {
            guard !manualQueued else { return }
            manualQueued = true
            pingView.text = s("ping.running")
            setEnabled(ping, false)
            while pinging { try? await Task.sleep(for: .milliseconds(100)) }
            manualQueued = false
        } else if pinging {
            return
        }
        pinging = true
        defer { pinging = false }

        // Latency: one round trip to the network's gateway first, so the row
        // fills in at once even when peers are slow to answer.
        if !gateway.isEmpty, let gr = try? await controller.ping(ip: gateway, count: 1, timeoutMs: 1000),
           gr.error.isEmpty {
            // Only a probe the core actually sent counts: a busy ping slot
            // says nothing about the network, so it leaves the last result.
            var l = GatewayLatency(measured: true)
            if let r = gr.results.first, r.received > 0 {
                (l.replied, l.ms) = (true, r.avgMs)
            } else {
                l.misses = 1
            }
            // A miss extends a recent streak; a reply ends it at once.
            if l.misses > 0 && Date().timeIntervalSince(gwLatencyAt) <= Self.gatewayMissTTL { l.misses += gwLatency.misses }
            (gwLatency, gwLatencyAt) = (l, Date())
        }

        var summary: String
        do {
            let pr = try await controller.ping(count: manual ? 3 : 1, intervalMs: manual ? 200 : nil, timeoutMs: 1000)
            if pr.error.isEmpty {
                latency = Dictionary(pr.results.map { ($0.ip, $0) }, uniquingKeysWith: { a, _ in a })
            }
            summary = pingSummary(pr, s)
        } catch {
            summary = pingSummary(nil, error: error.localizedDescription, s)
        }
        if manual { pingView.text = s("ping.title") }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        pingResultView.text = summary + " · " + f.string(from: Date())
        render()
    }

    @objc private func copyAddress() {
        let ip = addressIP
        guard !ip.isEmpty, ip != "—" else { return }
        copy(ip)
    }

    @objc private func copyValue(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? String, !value.isEmpty { copy(value) }
    }

    /// Copies the core's diagnostics. With the tunnel down or the core not
    /// answering, it copies what the app knows instead, so a report is never
    /// empty.
    @objc private func copyDiagnostics() {
        guard !copyingDiagnostics else { return }
        copyingDiagnostics = true
        setTitle(diagCopy, s("diag.collecting"))
        setEnabled(diagCopy, false)
        Task {
            let text: String
            do {
                text = try await controller.diagnostics()
            } catch {
                text = trayDiagnosticsFallback(appVersion: appVersion, tunnel: "\(controller.tunnelStatus)",
                                               error: error.localizedDescription)
            }
            copyingDiagnostics = false
            setTitle(diagCopy, s("diag.copy"))
            setEnabled(diagCopy, true)
            let pb = NSPasteboard.general
            pb.clearContents()
            if pb.setString(text, forType: .string) {
                notice.set("✓ " + s("diag.done"))
            } else {
                notice.set("⚠ " + s("copy.failed", "pasteboard"))
            }
            render()
        }
    }

    private func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if pb.setString(text, forType: .string) {
            notice.set("✓ " + s("copy.done", text))
        } else {
            notice.set("⚠ " + s("copy.failed", "pasteboard"))
        }
    }

    @objc private func openLogin() { open(loginURL) }
    @objc private func openConsole() { open(Self.consoleURL) }
    @objc private func openNativeConsole() { openConsoleWindow?() }
    @objc private func openLicense() { open(Self.projectLicenseURL) }
    @objc private func openSource() { open(Self.projectSourceURL) }
    @objc private func openPrivacyPolicy() { open(DataDeclaration.privacyPolicyURL.absoluteString) }
    @objc private func openTerms() { open(DataDeclaration.termsURL.absoluteString) }
    @objc private func deleteAccount() {
        if openAccountDeletion?() == true { return }
        open(Self.accountPageURL)
    }

    @objc private func showDataDeclaration() {
        let w = declarationWindow ?? DataDeclarationWindow(mode: .review, strings: s)
        declarationWindow = w
        w.show()
    }

    /// Console links carry the app-session marker (`client=app-mac`), so the
    /// web console shows no purchase UI (I-D4, guidelines 3.1.1 / 3.1.3).
    private func open(_ link: String) {
        guard !link.isEmpty, let url = URL(string: ConsoleLink.marked(link)) else { return }
        if !NSWorkspace.shared.open(url) {
            notice.report(okText: "", notice: "", error: s("error.open.browser"))
            render()
        }
    }

    /// Quit stops the tunnel first: users expect "Quit" to stop the VPN, not
    /// leave it running after the tray closes. It waits (up to
    /// TunnelController.stopTimeout) for the system to report it stopped.
    @objc private func quitClicked() {
        controller.stopPolling()
        Task {
            await controller.disconnectAndWait()
            NSApp.terminate(nil)
        }
    }

    // MARK: NSMenuDelegate

    /// Puts the device's quick actions at the top of its submenu.
    private func fillQuickActions(_ sub: NSMenu, entry: PeerMenuEntry?) {
        let key = ObjectIdentifier(sub)
        for item in actionItems[key] ?? [] {
            actionHandlers[item] = nil
            sub.removeItem(item)
        }
        guard let entry, let actions = quickActions?(entry), !actions.isEmpty else {
            actionItems[key] = []
            return
        }
        var added: [NSMenuItem] = []
        for (i, a) in actions.enumerated() {
            let item = NSMenuItem(title: a.title, action: #selector(runQuickAction(_:)), keyEquivalent: "")
            item.target = self
            item.isEnabled = a.enabled
            item.toolTip = a.help
            item.image = menuSymbol(a.symbol, size: RowMetrics.rootIconSize, tint: a.enabled ? .labelColor : .tertiaryLabelColor)
            actionHandlers[item] = a.perform
            sub.insertItem(item, at: i)
            added.append(item)
        }
        let separator = NSMenuItem.separator()
        sub.insertItem(separator, at: added.count)
        added.append(separator)
        actionItems[key] = added
    }

    @objc private func runQuickAction(_ sender: NSMenuItem) {
        actionHandlers[sender]?()
    }

    @objc private func openHelp() {
        NSWorkspace.shared.open(URL(string: "https://wantastic.app/docs")!)
    }

    public func menuWillOpen(_ opened: NSMenu) {
        // Size each row to what it shows now (the menu takes the widest).
        for item in opened.items {
            (item.view as? TrayRowView)?.fitWidth()
        }
        if openMenus == 0 {
            views.forEach { $0.sync() }
            // Rows follow their items' highlight while any menu shows.
            let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.views.forEach { $0.sync() } }
            }
            RunLoop.main.add(timer, forMode: .common)
            syncTimer = timer
        }
        openMenus += 1
        if opened === menu {
            // While the menu is open it pings on its own and polls every
            // second, so what it shows is live from the moment it opens.
            controller.isMenuOpen = true
            setHidden(firewallNotice, FirewallStealth.isOn() != true)
            render()
            startLivePing()
        } else if let row = peerRows.first(where: { $0.item.submenu === opened }) {
            fillQuickActions(opened, entry: row.entry)
        } else if opened === exitMenu || opened === accountMenu {
            if opened === accountMenu { refreshAccounts(force: true) }
            Task { await controller.refresh() }
        }
    }

    public func menuDidClose(_ closed: NSMenu) {
        if openMenus > 0 {
            openMenus -= 1
            if openMenus == 0 {
                syncTimer?.invalidate()
                syncTimer = nil
            }
        }
        if closed === menu {
            controller.isMenuOpen = false
            liveTask?.cancel()
            liveTask = nil
        }
    }

    private func startLivePing() {
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.controller.isMenuOpen else { return }
                if tunnelUp(self.lastState ?? .daemonDown) { await self.pingAll(manual: false) }
                try? await Task.sleep(for: Self.livePingEvery)
            }
        }
    }
}

#endif
