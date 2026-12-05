import AppKit
import WantasticAppModel
import WantasticConsole
import WantasticDevicePages
import WantasticKit
import WantasticMacUI
import WantasticTray

/// The menu bar while any window is open (MAC_MAIN_WINDOW.md section 11).
/// Rebuilt when a window becomes key, so dynamic items (exit nodes,
/// accounts, connect state) are current; validated per item.
@MainActor
final class MainMenuBuilder: NSObject, NSMenuItemValidation {
    private let hub: WindowHub
    private var model: MainWindowModel { hub.model }
    /// Builders are retained by their menu items' targets via this list.
    private static var current: MainMenuBuilder?

    init(hub: WindowHub) {
        self.hub = hub
    }

    func build() -> NSMenu {
        Self.current = self
        let m = model.mac
        let main = NSMenu()

        let app = NSMenu(title: "Wantastic")
        item(app, m("menu.about"), #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp)
        app.addItem(.separator())
        item(app, m("menu.settings"), #selector(settings), key: ",")
        item(app, m("menu.yourData"), #selector(yourData))
        app.addItem(.separator())
        item(app, m("menu.hide"), #selector(NSApplication.hide(_:)), key: "h", target: NSApp)
        item(app, m("menu.hideOthers"), #selector(NSApplication.hideOtherApplications(_:)), key: "h", mods: [.command, .option],
             target: NSApp)
        item(app, m("menu.showAll"), #selector(NSApplication.unhideAllApplications(_:)), target: NSApp)
        app.addItem(.separator())
        item(app, m("menu.quit"), #selector(quit), key: "q")
        add(app, to: main)

        let file = NSMenu(title: m("menu.file"))
        item(file, m("menu.newSSH"), #selector(newSSH), key: "k", mods: [.command, .shift])
        item(file, m("menu.newTab"), #selector(newTab), key: "t")
        item(file, m("menu.openDeviceWindow"), #selector(openDeviceWindow), key: "o", mods: [.command, .option])
        file.addItem(.separator())
        item(file, m("menu.close"), #selector(NSWindow.performClose(_:)), key: "w", target: nil)
        add(file, to: main)

        let edit = NSMenu(title: m("menu.edit"))
        item(edit, m("menu.undo"), Selector(("undo:")), key: "z", target: nil)
        item(edit, m("menu.redo"), Selector(("redo:")), key: "z", mods: [.command, .shift], target: nil)
        edit.addItem(.separator())
        item(edit, m("menu.cut"), #selector(NSText.cut(_:)), key: "x", target: nil)
        item(edit, m("menu.copy"), #selector(NSText.copy(_:)), key: "c", target: nil)
        item(edit, m("menu.paste"), #selector(NSText.paste(_:)), key: "v", target: nil)
        item(edit, m("menu.selectAll"), #selector(NSText.selectAll(_:)), key: "a", target: nil)
        edit.addItem(.separator())
        item(edit, m("menu.copyVPN"), #selector(copyVPN), key: "c", mods: [.command, .shift])
        item(edit, m("menu.find"), #selector(find), key: "f")
        add(edit, to: main)

        let view = NSMenu(title: m("menu.view"))
        for (i, entry) in SidebarItem.numbered.enumerated() {
            let it = item(view, m(entry.titleKey), #selector(showItem(_:)), key: "\(i + 1)")
            it.representedObject = entry.rawValue
        }
        view.addItem(.separator())
        item(view, m("menu.sidebar"), #selector(NSSplitViewController.toggleSidebar(_:)), key: "s", mods: [.command, .control],
             target: nil)
        item(view, m("menu.inspector"), #selector(toggleInspector), key: "i", mods: [.command, .option])
        view.addItem(.separator())
        item(view, m("menu.refresh"), #selector(refresh), key: "r")
        view.addItem(.separator())
        item(view, m("menu.larger"), #selector(fontBigger), key: "+")
        item(view, m("menu.smaller"), #selector(fontSmaller), key: "-")
        item(view, m("menu.actualSize"), #selector(fontReset), key: "0", mods: [.command, .option])
        view.addItem(.separator())
        item(view, m("menu.fullScreen"), #selector(NSWindow.toggleFullScreen(_:)), key: "f", mods: [.command, .control],
             target: nil)
        add(view, to: main)

        add(connectionMenu(), to: main)
        add(deviceMenu(), to: main)

        let window = NSMenu(title: m("menu.window"))
        item(window, m("menu.minimize"), #selector(NSWindow.performMiniaturize(_:)), key: "m", target: nil)
        item(window, m("menu.zoom"), #selector(NSWindow.performZoom(_:)), target: nil)
        window.addItem(.separator())
        item(window, m("menu.mainWindow"), #selector(showMainWindow), key: "0")
        window.addItem(.separator())
        item(window, m("menu.bringAll"), #selector(NSApplication.arrangeInFront(_:)), target: NSApp)
        add(window, to: main)
        NSApp.windowsMenu = window

        let help = NSMenu(title: m("menu.help"))
        item(help, m("menu.helpDocs"), #selector(helpDocs), key: "?")
        item(help, m("menu.privacy"), #selector(privacy))
        item(help, m("menu.webConsole"), #selector(webConsole))
        add(help, to: main)
        NSApp.helpMenu = help
        return main
    }

    private func connectionMenu() -> NSMenu {
        let m = model.mac
        let menu = NSMenu(title: m("menu.connection"))
        let up = model.controller.tunnelStatus.isUp
        item(menu, up ? m("menu.disconnect") : m("menu.connect"), #selector(toggleVPN), key: "d", mods: [.command, .shift])
        menu.addItem(.separator())
        let exit = NSMenu(title: m("menu.exitNode"))
        let picker = model.exitPicker
        let none = item(exit, m("menu.exitNone"), #selector(exitNone))
        none.state = picker.noneChecked ? .on : .off
        for row in picker.rows {
            let it = item(exit, "\(row.name)  \(row.detail)", #selector(exitUse(_:)))
            it.representedObject = row.ip
            it.state = row.checked ? .on : .off
            it.isEnabled = row.enabled
        }
        let exitRoot = NSMenuItem(title: m("menu.exitNode"), action: nil, keyEquivalent: "")
        exitRoot.submenu = exit
        menu.addItem(exitRoot)
        let home = model.home
        let local = item(menu, m("menu.shareLocal"), #selector(toggleLocal))
        local.state = home.localAccess.isOn ? .on : .off
        let offer = item(menu, m("menu.allowExit"), #selector(toggleOffer))
        offer.state = home.offer.isOn ? .on : .off
        let accounts = NSMenu(title: m("menu.account"))
        for a in model.controller.accounts {
            let it = item(accounts, a.name.isEmpty ? a.id : a.name, #selector(useAccount(_:)))
            it.representedObject = a.id
            it.state = a.active ? .on : .off
        }
        if !model.controller.accounts.isEmpty { accounts.addItem(.separator()) }
        item(accounts, m("menu.addAccount"), #selector(addAccount))
        let accountsRoot = NSMenuItem(title: m("menu.account"), action: nil, keyEquivalent: "")
        accountsRoot.submenu = accounts
        menu.addItem(accountsRoot)
        menu.addItem(.separator())
        item(menu, m("menu.pingAll"), #selector(pingAll), key: "r", mods: [.command, .shift])
        return menu
    }

    private func deviceMenu() -> NSMenu {
        let m = model.mac
        let menu = NSMenu(title: m("menu.device"))
        tool(menu, m("menu.ssh"), "ssh", key: "t", mods: [.command, .control])
        tool(menu, m("menu.vnc"), "vnc", key: "s", mods: [.command, .option])
        tool(menu, m("menu.rdp"), "rdp", key: "r", mods: [.command, .option])
        tool(menu, m("menu.web"), "web", key: "w", mods: [.command, .option])
        tool(menu, m("menu.winbox"), "winbox")
        tool(menu, m("menu.ping"), "ping", key: "p", mods: [.command, .option])
        tool(menu, m("menu.trace"), "trace", key: "t", mods: [.command, .option])
        menu.addItem(.separator())
        tool(menu, m("menu.nextTab"), "tab:-1", key: "\t", mods: [.control])
        tool(menu, m("menu.prevTab"), "tab:-2", key: "\t", mods: [.control, .shift])
        for n in 1...9 {
            tool(menu, m("menu.tabN", ["n": "\(n)"]), "tab:\(n)", key: "\(n)", mods: [.command, .option])
        }
        return menu
    }

    @discardableResult
    private func tool(_ menu: NSMenu, _ title: String, _ raw: String, key: String = "",
                      mods: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let it = item(menu, title, #selector(deviceTool(_:)), key: key, mods: mods)
        it.representedObject = raw
        return it
    }

    @discardableResult
    private func item(_ menu: NSMenu, _ title: String, _ action: Selector, key: String = "",
                      mods: NSEvent.ModifierFlags = [.command], target: AnyObject? = Optional<AnyObject>.some(NSNull())) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty { it.keyEquivalentModifierMask = mods }
        it.target = target is NSNull ? self : target
        menu.addItem(it)
        return it
    }

    private func add(_ submenu: NSMenu, to main: NSMenu) {
        let it = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        it.submenu = submenu
        main.addItem(it)
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let up = model.controller.tunnelStatus.isUp
        switch menuItem.action {
        case #selector(newTab): return hub.keyTerminal != nil
        case #selector(openDeviceWindow): return hub.focusedDeviceID != nil && NSApp.keyWindow === hub.main
        case #selector(deviceTool(_:)): return hub.focusedDeviceID != nil
        case #selector(copyVPN), #selector(pingAll), #selector(toggleLocal), #selector(toggleOffer), #selector(exitNone):
            return up
        case #selector(fontBigger), #selector(fontSmaller), #selector(fontReset): return hub.keyTerminal != nil
        case #selector(toggleInspector): return model.selection == .peers && NSApp.keyWindow === hub.main
        default: return true
        }
    }

    // MARK: Actions

    @objc private func settings() { hub.showSettings() }
    @objc private func yourData() { hub.showDeclaration() }
    @objc private func quit() { hub.quitFromMenu() }
    @objc private func newSSH() { hub.newSSHSession() }
    @objc private func newTab() { hub.newTerminalTab() }
    @objc private func openDeviceWindow() { if let id = hub.focusedDeviceID { hub.openDeviceWindow(id) } }
    @objc private func copyVPN() { model.copy(model.home.vpnIP) }
    @objc private func find() {
        hub.showMain()
        NotificationCenter.default.post(name: .wantasticFocusSearch, object: nil)
    }
    @objc private func showItem(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let item = SidebarItem(rawValue: raw) { hub.show(item) }
    }
    @objc private func toggleInspector() { NotificationCenter.default.post(name: .wantasticToggleInspector, object: nil) }
    @objc private func refresh() { NotificationCenter.default.post(name: .wantasticRefresh, object: nil) }
    @objc private func fontBigger() { NotificationCenter.default.post(name: .wantasticTerminalFont, object: 1) }
    @objc private func fontSmaller() { NotificationCenter.default.post(name: .wantasticTerminalFont, object: -1) }
    @objc private func fontReset() { NotificationCenter.default.post(name: .wantasticTerminalFont, object: 0) }
    @objc private func toggleVPN() { Task { await model.toggleTunnel() } }
    @objc private func exitNone() { Task { await model.stopUsingExit() } }
    @objc private func exitUse(_ sender: NSMenuItem) {
        guard let ip = sender.representedObject as? String else { return }
        let name = model.exitPicker.rows.first { $0.ip == ip }?.name ?? ip
        Task { await model.useExit(ip: ip, name: name) }
    }
    @objc private func toggleLocal() { Task { await model.setLocalAccess(!model.home.localAccess.isOn) } }
    @objc private func toggleOffer() { Task { await model.setExitOffer(!model.home.offer.isOn) } }
    @objc private func useAccount(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { Task { await model.useAccount(id) } }
    }
    @objc private func addAccount() { Task { await model.addAccount() } }
    @objc private func pingAll() { Task { await model.ping(ip: nil, count: 3) } }
    @objc private func deviceTool(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = hub.focusedDeviceID else { return }
        NotificationCenter.default.post(name: .wantasticDeviceTool, object: raw, userInfo: ["device": id])
    }
    @objc private func showMainWindow() { hub.showMain() }
    @objc private func helpDocs() { NSWorkspace.shared.open(WTHelp.docsURL) }
    @objc private func privacy() { NSWorkspace.shared.open(ConsoleLink.marked(DataDeclaration.privacyPolicyURL)) }
    @objc private func webConsole() { model.consoleSession().open(.dashboard) }
}
