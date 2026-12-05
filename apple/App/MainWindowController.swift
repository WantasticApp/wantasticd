import AppKit
import Observation
import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit
import WantasticMacUI
import WantasticTerminal
import WantasticTray

/// The settings window's selected tab, so the app can open it at a tab.
@MainActor
@Observable
final class SettingsState {
    var tab: SettingsTab = .general
}

private struct SettingsRoot: View {
    let model: MainWindowModel
    let hooks: SettingsHooks
    @Bindable var state: SettingsState

    var body: some View {
        SettingsView(model: model, hooks: hooks, tab: $state.tab)
    }
}

/// Every window of the app (MAC_MAIN_WINDOW.md section 2.4): the one main
/// window, one device window per device, any number of terminal windows
/// (native tabs) and Settings. While any is open the app is a regular app
/// (Dock icon, main menu); when the last closes it is menu-bar only again.
/// The console session belongs to the main and device windows and ends when
/// the last of them closes.
@MainActor
final class WindowHub: NSObject, NSWindowDelegate {
    let model: MainWindowModel
    let settingsHooks: SettingsHooks
    private(set) var main: NSWindow?
    private var settings: NSWindow?
    private let settingsState = SettingsState()
    private var deviceWindows: [String: NSWindow] = [:]
    private var terminals: [ObjectIdentifier: (NSWindow, TerminalSessionModel)] = [:]
    var onQuit: () -> Void = {}
    var showDeclaration: () -> Void = {}

    init(model: MainWindowModel, settingsHooks: SettingsHooks) {
        self.model = model
        self.settingsHooks = settingsHooks
        super.init()
        model.hooks.openTerminal = { [weak self] target, credentials in self?.openTerminal(target, credentials: credentials) }
        model.hooks.openDeviceWindow = { [weak self] id in self?.openDeviceWindow(id) }
        model.hooks.openSettings = { [weak self] tab in self?.showSettings(tab) }
        model.hooks.ensureMainWidth = { [weak self] width in
            guard let window = self?.main, window.contentLayoutRect.width < width else { return }
            var frame = window.frame
            let extra = width - window.contentLayoutRect.width
            frame.size.width += extra
            if let screen = window.screen?.visibleFrame, frame.maxX > screen.maxX {
                frame.origin.x = max(screen.minX, screen.maxX - frame.width)
            }
            window.setFrame(frame, display: true, animate: true)
        }
        observeTunnel()
    }

    var terminalSessionCount: Int { terminals.values.filter { $0.1.isConnected }.count }

    // MARK: Main window

    func showMain() {
        guard DataDeclaration.isAccepted() || MacFixtureSwitch.isOn else { return }
        if main == nil { buildMain() }
        becomeRegular()
        main?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildMain() {
        let hosting = NSHostingController(rootView: MainRootView(model: model))
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.title = model.mac("window.title")
        window.contentMinSize = NSSize(width: MacScale.windowMinWidth, height: 600)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.tabbingMode = .disallowed
        window.identifier = NSUserInterfaceItemIdentifier("main")
        window.delegate = self
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.center()
        model.mainWindowWidth = window.contentLayoutRect.width
        // Fixtures always start at the default size (screenshots).
        if !MacFixtureSwitch.isOn { window.setFrameAutosaveName("WantasticMainWindow") }
        main = window
        #if DEBUG
        if MacFixtureSwitch.isOn {
            if let appearance = MacFixture.forcedAppearance { window.appearance = appearance }
            // For screenshots (screencapture -l <id>).
            if let raw = MacFixture.argument("-UITestWindowSize") {
                let parts = raw.split(separator: "x").compactMap { Double($0) }
                if parts.count == 2 { window.setContentSize(NSSize(width: parts[0], height: parts[1])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                print("WANTASTIC_WINDOW_ID=\(window.windowNumber)")
                fflush(stdout)
            }
            // Screenshots while the screen is locked (screencapture then
            // records black): the window draws itself into a PNG and quits.
            if let path = MacFixture.argument("-UITestSnapshot") {
                let delay = Double(MacFixture.argument("-UITestSnapshotDelay") ?? "") ?? 4
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    let view = window.contentView?.superview ?? window.contentView!
                    // Vibrant views (sidebar, toolbar) only draw into a
                    // bitmap when they are not blending with the desktop.
                    func flatten(_ v: NSView) {
                        if let e = v as? NSVisualEffectView { e.state = .inactive; e.blendingMode = .withinWindow }
                        v.subviews.forEach(flatten)
                    }
                    flatten(view)
                    func tables(_ v: NSView) {
                        if let t = v as? NSTableView {
                            print("WANTASTIC_TABLE \(type(of: t)) rows=\(t.numberOfRows) frame=\(t.convert(t.bounds, to: nil)) hidden=\(t.isHiddenOrHasHiddenAncestor)")
                        }
                        v.subviews.forEach(tables)
                    }
                    tables(view)
                    view.layoutSubtreeIfNeeded()
                    view.display()
                    if MacFixture.argument("-UITestSnapshotLayer") != nil, let layer = view.layer {
                        let scale = window.backingScaleFactor
                        let size = view.bounds.size
                        if let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                               bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                            ctx.scaleBy(x: scale, y: scale)
                            layer.render(in: ctx)
                            if let image = ctx.makeImage() {
                                let rep = NSBitmapImageRep(cgImage: image)
                                let url = FileManager.default.temporaryDirectory.appendingPathComponent((path as NSString).lastPathComponent)
                                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                                print("WANTASTIC_SNAPSHOT=\(url.path)")
                            }
                        }
                    } else if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: rep)
                        // The sidebar list does not draw with its window:
                        // draw it on its own and lay it over its place.
                        // Only the sidebar's list (at the window's leading
                        // edge), and only its cells: they paint no background.
                        func outlines(_ v: NSView) -> [NSView] {
                            if let o = v as? NSOutlineView, o.convert(o.bounds, to: nil).minX < 5 {
                                return (0..<o.numberOfRows).compactMap { o.rowView(atRow: $0, makeIfNecessary: false) }
                                    .flatMap { $0.subviews }
                            }
                            return v.subviews.flatMap(outlines)
                        }
                        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                            NSGraphicsContext.saveGraphicsState()
                            NSGraphicsContext.current = ctx
                            window.effectiveAppearance.performAsCurrentDrawingAppearance {
                            for list in outlines(view) {
                                (list as? NSTableRowView)?.isEmphasized = false
                                guard let part = list.bitmapImageRepForCachingDisplay(in: list.bounds) else { continue }
                                list.cacheDisplay(in: list.bounds, to: part)
                                var frame = list.convert(list.bounds, to: view)
                                if !view.isFlipped { frame.origin.y = frame.origin.y } else { frame.origin.y = view.bounds.height - frame.maxY }
                                part.draw(in: frame)
                            }
                            }
                            NSGraphicsContext.restoreGraphicsState()
                        }
                        // Vibrant areas come out transparent: put the window's
                        // background colour under them.
                        let out = NSImage(size: view.bounds.size)
                        out.lockFocus()
                        window.effectiveAppearance.performAsCurrentDrawingAppearance {
                            NSColor.windowBackgroundColor.setFill()
                            view.bounds.fill()
                        }
                        rep.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                        out.unlockFocus()
                        let flat = out.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) } ?? rep
                        // The sandbox allows the container's temporary folder.
                        let url = FileManager.default.temporaryDirectory.appendingPathComponent((path as NSString).lastPathComponent)
                        try? flat.representation(using: .png, properties: [:])?.write(to: url)
                        print("WANTASTIC_SNAPSHOT=\(url.path)")
                    }
                    print("WANTASTIC_SNAPSHOT_DONE")
                    fflush(stdout)
                    exit(0)
                }
            }
        }
        #endif
    }

    /// Shows a sidebar item (menus, tray, deep links).
    func show(_ item: SidebarItem) {
        showMain()
        model.search = ""
        model.selection = item
    }

    // MARK: Device windows (one per device)

    func openDeviceWindow(_ id: String) {
        if let window = deviceWindows[id] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard let device = model.consoleDevice(id: id) else { return }
        let root = DevicePageView(model: model, device: device)
            .environment(\.consoleStrings, model.consoleStrings)
            .environment(\.layoutDirection, model.isRightToLeft ? .rightToLeft : .leftToRight)
            .modifier(DeviceWindowAlerts(model: model))
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.title = device.displayName
        window.subtitle = device.assignedIp
        window.minSize = NSSize(width: 600, height: 480)
        window.setContentSize(NSSize(width: 900, height: 720))
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.identifier = NSUserInterfaceItemIdentifier("device-\(id)")
        window.delegate = self
        window.center()
        deviceWindows[id] = window
        becomeRegular()
        window.makeKeyAndOrderFront(nil)
    }

    /// The device of the key window (device window or the main window's page).
    var focusedDeviceID: String? {
        if let key = NSApp.keyWindow, let id = deviceWindows.first(where: { $0.value === key })?.key { return id }
        if NSApp.keyWindow === main, model.selection == .devices { return model.selectedDeviceID }
        return nil
    }

    // MARK: Terminal windows

    func openTerminal(_ target: SSHTarget, credentials: SSHCredentials?, tabbedWith: NSWindow? = nil) {
        let session = TerminalSessionModel(target: target, knownHosts: model.terminal.knownHosts,
                                           secrets: model.terminal.secrets, strings: model.deviceStrings)
        session.pathWord = model.tunnelPeer(publicKey: target.deviceID).map {
            model.strings(PeerBadge.of($0).titleKey)
        }
        // Started before the view appears, so its own saved-credential
        // connect (onAppear) sees a session already under way.
        if let credentials { session.connect(credentials) }
        let hosting = NSHostingController(rootView: TerminalWindowView(session: session, services: model.terminal,
                                                                       strings: model.deviceStrings))
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.title = target.title
        window.minSize = NSSize(width: 480, height: 300)
        window.setContentSize(NSSize(width: 720, height: 460))
        window.isReleasedWhenClosed = false
        window.tabbingIdentifier = "app.wantastic.terminal"
        window.tabbingMode = .preferred
        window.identifier = NSUserInterfaceItemIdentifier("term-\(session.id.uuidString)")
        window.delegate = self
        terminals[ObjectIdentifier(window)] = (window, session)
        becomeRegular()
        if let tabbedWith {
            tabbedWith.addTabbedWindow(window, ordered: .above)
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        #if DEBUG
        if MacFixtureSwitch.isOn {
            print("WANTASTIC_TERMINAL_ID=\(window.windowNumber)")
            fflush(stdout)
        }
        #endif
        trackTitle(window, session)
    }

    private func trackTitle(_ window: NSWindow, _ session: TerminalSessionModel) {
        withObservationTracking {
            _ = session.target
        } onChange: { [weak self, weak window] in
            Task { @MainActor in
                guard let self, let window else { return }
                window.title = session.target.title
                self.trackTitle(window, session)
            }
        }
    }

    var keyTerminal: TerminalSessionModel? {
        guard let key = NSApp.keyWindow else { return nil }
        return terminals[ObjectIdentifier(key)]?.1
    }

    /// ⌘T: a new session to the same device, as a tab.
    func newTerminalTab() {
        guard let key = NSApp.keyWindow, let session = terminals[ObjectIdentifier(key)]?.1 else { return }
        openTerminal(session.target, credentials: nil, tabbedWith: key)
    }

    /// ⌘N in a terminal: a new window to the same device.
    func newTerminalWindow() {
        guard let session = keyTerminal else { return }
        openTerminal(session.target, credentials: nil)
    }

    /// ⇧⌘K: pick one of this tunnel's peers.
    func newSSHSession() {
        let peers = model.peers
        guard !peers.isEmpty else {
            show(.devices)
            return
        }
        let alert = NSAlert()
        alert.messageText = model.deviceStrings("term.title")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26))
        for p in peers { popup.addItem(withTitle: "\(PeerList.displayName(p))  \(p.assignedIP)") }
        alert.accessoryView = popup
        alert.addButton(withTitle: model.deviceStrings("term.connect"))
        alert.addButton(withTitle: model.deviceStrings("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let p = peers[popup.indexOfSelectedItem]
        let port = model.endpoints(publicKey: p.publicKey).first { $0.kind == .ssh }?.port ?? 22
        model.openRemote(.ssh, name: PeerList.displayName(p), publicKey: p.publicKey, address: p.assignedIP, port: port)
    }

    /// The VPN going down ends every session with a line saying so.
    private func observeTunnel() {
        withObservationTracking {
            _ = model.controller.tunnelStatus
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.model.controller.tunnelStatus.isUp {
                    for (_, session) in self.terminals.values { session.vpnDisconnected() }
                }
                self.observeTunnel()
            }
        }
    }

    // MARK: Settings

    func showSettings(_ tab: SettingsTab = .general) {
        settingsState.tab = tab
        if settings == nil {
            let hosting = NSHostingController(rootView: SettingsRoot(model: model, hooks: settingsHooks, state: settingsState))
            let window = NSWindow(contentViewController: hosting)
            window.styleMask = [.titled, .closable]
            window.title = model.mac("settings.title")
            window.isReleasedWhenClosed = false
            window.identifier = NSUserInterfaceItemIdentifier("settings")
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("WantasticSettingsWindow")
            settings = window
        }
        becomeRegular()
        settings?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Lifecycle

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let (_, session) = terminals[ObjectIdentifier(sender)], session.isConnected else { return true }
        let alert = NSAlert()
        alert.messageText = model.deviceStrings("term.closeTitle")
        alert.informativeText = model.deviceStrings("term.closeBody", ["target": session.target.title])
        alert.addButton(withTitle: model.deviceStrings("term.closeConfirm"))
        alert.addButton(withTitle: model.deviceStrings("common.cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === main {
            main = nil
        } else if window === settings {
            settings = nil
        } else if let id = deviceWindows.first(where: { $0.value === window })?.key {
            deviceWindows[id] = nil
        } else if let (_, session) = terminals.removeValue(forKey: ObjectIdentifier(window)) {
            session.close()
        }
        // The console connection ends with the last window that uses it.
        if main == nil && deviceWindows.isEmpty {
            Task { await model.teardown() }
        }
        DispatchQueue.main.async { [weak self] in self?.updateActivationPolicy() }
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === main else { return }
        model.mainWindowWidth = window.contentLayoutRect.width
    }

    func windowDidBecomeKey(_ notification: Notification) {
        NSApp.mainMenu = MainMenuBuilder(hub: self).build()
    }

    private var anyWindowOpen: Bool {
        main != nil || settings != nil || !deviceWindows.isEmpty || !terminals.isEmpty
    }

    private func becomeRegular() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.mainMenu = MainMenuBuilder(hub: self).build()
    }

    private func updateActivationPolicy() {
        if !anyWindowOpen { NSApp.setActivationPolicy(.accessory) }
    }

    /// ⌘Q from the app menu (owner decision M6, option b): quit completely
    /// (stops the VPN, as the tray's Quit) or keep running in the menu bar.
    func quitFromMenu() {
        let alert = NSAlert()
        alert.messageText = model.mac("quit.title")
        let count = terminalSessionCount
        alert.informativeText = count > 0 ? model.mac("quit.bodySessions", ["count": "\(count)"]) : model.mac("quit.body")
        alert.addButton(withTitle: model.mac("quit.quit"))
        alert.addButton(withTitle: model.mac("quit.keep"))
        alert.addButton(withTitle: model.deviceStrings("common.cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            onQuit()
        case .alertSecondButtonReturn:
            closeAllWindows()
        default:
            break
        }
    }

    func closeAllWindows() {
        for (_, (window, session)) in terminals {
            session.close()
            window.close()
        }
        for window in deviceWindows.values { window.close() }
        settings?.close()
        main?.close()
    }
}

/// The launcher's alerts in device windows too.
private struct DeviceWindowAlerts: ViewModifier {
    let model: MainWindowModel

    func body(content: Content) -> some View {
        content.alert(model.launcher.alert?.title ?? "",
                      isPresented: Binding(get: { model.launcher.alert != nil }, set: { if !$0 { model.launcher.alert = nil } })) {
            Button(model.deviceStrings("common.getHelp")) { NSWorkspace.shared.open(WTHelp.docsURL) }
            Button(model.deviceStrings("common.close"), role: .cancel) {}
        } message: {
            Text(model.launcher.alert?.message ?? "")
        }
    }
}

/// Whether the UI fixtures run (always false in Release).
enum MacFixtureSwitch {
    @MainActor static var isOn: Bool {
        #if DEBUG
        return MacFixture.isOn
        #else
        return false
        #endif
    }
}
