import AppKit
import SwiftUI
import WantasticConsole
import WantasticKit
import WantasticTray

/// The native console window ("Open Wantastic…" in the tray). One window; a
/// second open brings it to the front. While it is open the app is a
/// regular app (Dock icon, main menu, ⌘-Tab) and goes back to menu-bar only
/// when it closes. Closing it ends its console connection.
@MainActor
final class ConsoleWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var session: ConsoleSession?
    private let makeSession: @MainActor () -> ConsoleSession
    private let strings: ConsoleStrings

    init(strings: ConsoleStrings, makeSession: @escaping @MainActor () -> ConsoleSession) {
        self.strings = strings
        self.makeSession = makeSession
    }

    var isVisible: Bool { window?.isVisible ?? false }

    /// Shows the window; never before the data declaration was accepted
    /// (no console request goes out until then).
    func show() {
        guard DataDeclaration.isAccepted() else { return }
        if window == nil { build() }
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = mainMenu()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Shows the window at one sidebar section (About › "Delete account…"
    /// opens `.account`).
    func show(section: ConsoleSection) {
        show()
        session?.requestedSection = section
    }

    private func build() {
        let session = makeSession()
        let hosting = NSHostingController(rootView: ConsoleRootView(session: session))
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.title = strings("window.title")
        window.minSize = NSSize(width: 900, height: 600)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("WantasticConsoleWindow")
        self.window = window
        self.session = session
    }

    func windowWillClose(_ notification: Notification) {
        if let session {
            // Ends the session's connection pumps, the screens' event
            // streams and the socket, so nothing outlives the window.
            Task { await session.teardown() }
        }
        session = nil
        window = nil
        NSApp.setActivationPolicy(.accessory)
    }

    // MARK: Main menu (while the window is open)

    private func mainMenu() -> NSMenu {
        let s = strings
        let main = NSMenu()

        let app = NSMenu(title: "Wantastic")
        app.addItem(withTitle: s("menu.about"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: s("menu.hide"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: s("menu.hideOthers"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: s("menu.showAll"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        add(app, to: main)

        let file = NSMenu(title: s("menu.file"))
        file.addItem(withTitle: s("menu.close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        add(file, to: main)

        let edit = NSMenu(title: s("menu.edit"))
        edit.addItem(withTitle: s("menu.undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: s("menu.redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: s("menu.cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: s("menu.copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: s("menu.paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: s("menu.selectAll"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        add(edit, to: main)

        let view = NSMenu(title: s("menu.view"))
        let sidebar = view.addItem(withTitle: s("menu.sidebar"), action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        let full = view.addItem(withTitle: s("menu.fullScreen"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        add(view, to: main)

        let windowMenu = NSMenu(title: s("menu.window"))
        windowMenu.addItem(withTitle: s("menu.minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: s("menu.zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let console = windowMenu.addItem(withTitle: s("window.title"), action: #selector(showFromMenu), keyEquivalent: "0")
        console.target = self
        add(windowMenu, to: main)
        NSApp.windowsMenu = windowMenu

        let help = NSMenu(title: s("menu.help"))
        let privacy = help.addItem(withTitle: s("menu.privacy"), action: #selector(openPrivacy), keyEquivalent: "")
        privacy.target = self
        let web = help.addItem(withTitle: s("menu.webConsole"), action: #selector(openWebConsole), keyEquivalent: "")
        web.target = self
        add(help, to: main)
        NSApp.helpMenu = help
        return main
    }

    private func add(_ submenu: NSMenu, to main: NSMenu) {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        main.addItem(item)
    }

    @objc private func showFromMenu() { show() }
    @objc private func openPrivacy() { NSWorkspace.shared.open(ConsoleLink.marked(DataDeclaration.privacyPolicyURL)) }
    @objc private func openWebConsole() {
        if let session { NSWorkspace.shared.open(ConsoleLink.marked(session.services.endpoints.base, force: true)) }
    }
}
