import XCTest

/// Walks the iOS app over its Debug fixtures (`-UITestFixtures`: a fake
/// tunnel with 8 peers and 3 exit nodes, and a signed-in console with fake
/// data; ios/App/Support/UITestFixtures.swift). Nothing reaches the network,
/// the Keychain or the system VPN configuration. The screens follow
/// ios/UI_REDESIGN.md: Home's tiles and attention card, the exit-node and
/// search sheets, the Peers filter, the Console dashboard.
///
/// Screenshots go to $SCREENSHOT_DIR when set (xcodebuild passes
/// TEST_RUNNER_SCREENSHOT_DIR through) and are always attached to the result.
@MainActor
final class WantasticiOSUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        app?.terminate()
        app = nil
    }

    // MARK: Helpers

    @discardableResult
    private func launch(_ extra: [String] = [], language: String = "en", connected: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["-UITestFixtures", "-AppleLanguages", "(\(language))",
                    "-AppleLocale", language == "ar" ? "ar_SA" : "en_US"]
        if connected { args.append("-UITestConnected") }
        app.launchArguments = args + extra
        app.launch()
        self.app = app
        XCTAssertTrue(app.switches["connectControl"].waitForExistence(timeout: 20), "Home did not appear")
        return app
    }

    private func wait(_ element: XCUIElement, _ predicate: String, timeout: TimeInterval = 10,
                      file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed, "timed out waiting for \(predicate) on \(element)", file: file, line: line)
    }

    private func tabButton(_ index: Int) -> XCUIElement {
        app.tabBars.buttons.element(boundBy: index)
    }

    /// Opens tab `index` (0 Home, 1 Peers, 2 Console, 3 Settings) and waits
    /// for `marker` (an element only that tab shows).
    private func openTab(_ index: Int, marker: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        // iOS 26: the tab bar minimizes while a list scrolls down (one
        // button left); scrolling back up, or a tap on the small bar, brings
        // the others back.
        for attempt in 0..<6 where app.tabBars.buttons.count < 4 {
            if attempt % 2 == 0 {
                app.swipeDown(velocity: .fast)
            } else if app.tabBars.buttons.firstMatch.exists {
                app.tabBars.buttons.firstMatch.tap()
            }
        }
        // A right-to-left tab bar may list its buttons the other way round;
        // a tap during a navigation pop can be lost: try both, a few times.
        for attempt in 0..<4 where !marker.waitForExistence(timeout: attempt == 0 ? 0 : 3) {
            tabButton(attempt % 2 == 0 ? index : 3 - index).tap()
        }
        if !marker.waitForExistence(timeout: 10) {
            screenshot("failure-tab-\(index)")
            XCTFail("tab \(index) did not show \(marker)\n\(app.debugDescription)", file: file, line: line)
        }
    }

    /// Any element whose label contains `fragment` (rows combine their
    /// texts into one accessibility element).
    private func text(_ fragment: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
    }

    private var homeMarker: XCUIElement { app.switches["connectControl"] }
    private var peersMarker: XCUIElement { app.buttons["pingAll"] }
    private var consoleMarker: XCUIElement { app.buttons["console-overview"] }
    private var settingsMarker: XCUIElement { app.collectionViews["settingsList"] }
    private var settingsDeleteAccount: XCUIElement { app.buttons["settingsDeleteAccount"] }

    /// Scrolls until `element` is on screen and clear of the tab bar (lists
    /// make rows only when they scroll in).
    private func reveal(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let tabBarTop = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : .greatestFiniteMagnitude
        let window = app.windows.firstMatch.frame
        // Not made yet: it may be above (scroll back first) or below.
        for _ in 0..<3 where !element.exists {
            app.swipeDown(velocity: .fast)
        }
        for _ in 0..<14 {
            if element.exists, element.isHittable, element.frame.maxY < tabBarTop - 4 { return }
            if element.exists, element.frame.midY < window.midY {
                // Above the visible rows (under the bars): scroll back.
                app.swipeDown(velocity: .slow)
            } else {
                app.swipeUp(velocity: .slow)
            }
        }
        XCTAssertTrue(element.exists && element.isHittable, "could not scroll to \(element)", file: file, line: line)
    }

    /// Waits for `element`; on failure a screenshot and the hierarchy.
    @discardableResult
    private func require(_ element: XCUIElement, _ name: String, timeout: TimeInterval = 10,
                         file: StaticString = #filePath, line: UInt = #line) -> Bool {
        if element.waitForExistence(timeout: timeout) { return true }
        screenshot("failure-" + name)
        XCTFail("missing \(name)\n\(app.debugDescription)", file: file, line: line)
        return false
    }

    /// Scrolls Home back until the connect control is clear of the
    /// navigation bar (with an inline title it can sit half under the bar
    /// and still count as hittable).
    private func scrollToTop() {
        for _ in 0..<4 {
            let barBottom = app.navigationBars.firstMatch.exists ? app.navigationBars.firstMatch.frame.maxY : 0
            if homeMarker.exists, homeMarker.isHittable, homeMarker.frame.minY >= barBottom { return }
            app.swipeDown(velocity: .fast)
        }
    }

    /// Taps a SwiftUI switch on its knob (a tap on the row's label does nothing).
    private func flip(_ toggle: XCUIElement) {
        let inner = toggle.switches.firstMatch
        if inner.exists {
            inner.tap()
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        }
    }

    private func back() {
        // Right after a sheet closes the back button can be briefly
        // unhittable (the tap then lands nowhere): wait for it.
        let button = app.navigationBars.buttons.element(boundBy: 0)
        _ = button.waitForExistence(timeout: 5)
        for _ in 0..<20 where !button.isHittable {
            Thread.sleep(forTimeInterval: 0.25)
        }
        button.tap()
    }

    /// An element by accessibility identifier, whatever its type.
    private func id(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Opens the exit-node sheet from Home's Exit tile.
    private func openExitSheet() {
        scrollToTop()
        let tile = app.buttons["exitNodeRow"]
        reveal(tile)
        tile.tap()
        require(app.buttons["exit-none"], "exit sheet", timeout: 5)
    }

    /// The search sheet closes when its search ends: the system's close
    /// button beside the active field (either side, for right to left), else
    /// the sheet's own.
    private func endSearchSheet() {
        let own = app.buttons["searchClose"]
        if own.exists && own.isHittable {
            own.tap()
        } else {
            let field = app.searchFields.firstMatch.frame
            let beside = app.buttons.allElementsBoundByIndex.first { button in
                let f = button.frame
                return abs(f.midY - field.midY) < 12 && !field.contains(CGPoint(x: f.midX, y: f.midY)) && button.isHittable
            }
            if let beside { beside.tap() } else { app.swipeDown(velocity: .fast) }
        }
        XCTAssertTrue(app.searchFields.firstMatch.waitForNonExistence(timeout: 5), "the search sheet should close")
    }

    private func closeSheet(_ identifier: String) {
        let close = app.buttons[identifier]
        require(close, identifier, timeout: 5)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5), "\(identifier): the sheet should close")
    }

    private func screenshot(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name + ".png")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: url)
        }
    }

    // MARK: The whole app, English

    func testEveryScreenAndMainAction() {
        launch(["-UITestLight"])
        let hero = app.switches["connectControl"]

        // Connect: connecting, then connected.
        wait(hero, "value BEGINSWITH 'Disconnected'")
        hero.tap()
        wait(hero, "value BEGINSWITH 'Connected'", timeout: 15)

        // This device: VPN IP and traffic once connected.
        XCTAssertTrue(text("10.255.0.12").waitForExistence(timeout: 5))

        // The four tiles have values once connected.
        let exitRow = app.buttons["exitNodeRow"]
        wait(exitRow, "label CONTAINS 'Off'", timeout: 10)
        wait(app.buttons["tileDevices"], "label CONTAINS '6'", timeout: 10)

        // Exit node (a sheet from the Exit tile): choose nyc-exit, see it in
        // use, then stop using it.
        openExitSheet()
        let nyc = app.buttons["exit-10.255.0.2"]
        XCTAssertTrue(nyc.waitForExistence(timeout: 5))
        wait(nyc, "isEnabled == true")
        XCTAssertFalse(app.buttons["exit-10.255.0.8"].isEnabled, "an offline exit node must not be choosable")
        nyc.tap()
        wait(nyc, "isSelected == true", timeout: 10)
        closeSheet("exitSheetClose")
        wait(exitRow, "label CONTAINS 'nyc-exit'", timeout: 10)
        scrollToTop()
        wait(hero, "value CONTAINS 'nyc-exit'", timeout: 10)
        openExitSheet()
        let none = app.buttons["exit-none"]
        none.tap()
        wait(none, "isSelected == true", timeout: 10)
        closeSheet("exitSheetClose")
        scrollToTop()
        wait(hero, "value BEGINSWITH 'Connected'", timeout: 10)
        wait(exitRow, "label CONTAINS 'Not in use'", timeout: 10)

        // Offer as exit node, then local access: each switch flips and stays.
        let offer = app.switches["offerToggle"]
        reveal(offer)
        wait(offer, "isEnabled == true")
        XCTAssertEqual(offer.value as? String, "0")
        flip(offer)
        wait(offer, "value == '1'")
        let local = app.switches["localToggle"]
        reveal(local)
        wait(local, "isEnabled == true")
        flip(local)
        wait(local, "value == '1'")
        flip(local)
        wait(local, "value == '0'")
        scrollToTop()

        // Peers: 8 peers in two sections, ping all, search, a detail page.
        openTab(1, marker: peersMarker)
        for name in ["nyc-exit", "paris-vps", "home-router", "build-server", "alex-macbook", "nas", "old-laptop",
                     "office-printer"] {
            _ = text(name).waitForExistence(timeout: 2)
            reveal(text(name))
        }
        app.swipeDown(velocity: .fast)
        app.swipeDown(velocity: .fast)
        let pingAll = app.buttons["pingAll"]
        pingAll.tap()
        wait(pingAll, "isEnabled == true", timeout: 15)
        reveal(text("No reply"))
        // build-server finds its direct path after a few status reads.
        reveal(text("build-server"))
        wait(text("build-server"), "label CONTAINS 'Direct'", timeout: 10)
        app.swipeDown(velocity: .fast)
        app.swipeDown(velocity: .fast)
        reveal(text("home-router"))
        text("home-router").tap()
        XCTAssertTrue(app.navigationBars["home-router"].waitForExistence(timeout: 5))
        let pingOne = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ping'")).firstMatch
        XCTAssertTrue(pingOne.waitForExistence(timeout: 5))
        pingOne.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'went direct' OR label CONTAINS 'direct'"))
            .firstMatch.waitForExistence(timeout: 10))
        back()
        let search = app.searchFields.firstMatch
        if !search.exists { app.swipeDown() }
        if search.waitForExistence(timeout: 3) {
            search.tap()
            search.typeText("nas")
            XCTAssertTrue(text("nas").waitForExistence(timeout: 5))
            XCTAssertFalse(text("paris-vps").exists)
            // Clear the query and close the keyboard (the Cancel button's
            // form differs between iOS versions).
            search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
            if let close = ["Cancel", "Close"].map({ app.buttons[$0] }).first(where: \.exists) {
                close.tap()
            }
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the keyboard should close")
            XCTAssertTrue(text("paris-vps").waitForExistence(timeout: 5) || text("alex-macbook").exists)
        }

        // Console: overview, devices, account (deletion up to the last step,
        // then cancel), billing.
        openTab(2, marker: consoleMarker)
        consoleMarker.tap()
        XCTAssertTrue(text("SSH session on home-router").waitForExistence(timeout: 10))
        back()
        app.buttons["console-devices"].tap()
        XCTAssertTrue(text("alex-macbook").waitForExistence(timeout: 10))
        XCTAssertTrue(text("Alex's iPhone").exists)
        back()
        app.buttons["console-account"].tap()
        walkAccountDeletionAndCancel()
        back()
        // On an SE the Manage list's last row starts below the fold.
        reveal(app.buttons["console-billing"])
        app.buttons["console-billing"].tap()
        XCTAssertTrue(app.navigationBars["Billing"].waitForExistence(timeout: 10))
        XCTAssertTrue(text("Standard").waitForExistence(timeout: 10))
        back()
        // The dashboard tiles open their sections.
        wait(app.buttons["consoleTileDevices"], "label CONTAINS '6'", timeout: 10)
        app.buttons["consoleTileDevices"].tap()
        XCTAssertTrue(app.navigationBars["Devices"].waitForExistence(timeout: 10))
        back()

        // Settings: accounts, then Delete account leads to the console's
        // Account page.
        openTab(3, marker: settingsMarker)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Personal'")).firstMatch
            .waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Work'")).firstMatch.exists)
        reveal(settingsDeleteAccount)
        settingsDeleteAccount.tap()
        walkAccountDeletionAndCancel()

        // Disconnect.
        openTab(0, marker: homeMarker)
        scrollToTop()
        hero.tap()
        wait(hero, "value BEGINSWITH 'Disconnected'", timeout: 10)
    }

    /// From the console's Account page: open the deletion sheet, type the
    /// email and a password, check the final button is enabled, cancel.
    /// iOS offers to save the typed password ("Save Password?") once the
    /// deletion sheet closes; it covers the screen (the back button is then
    /// unhittable). Not Now.
    private func dismissSavePasswordPrompt() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for owner in [app!, springboard] {
            let notNow = owner.buttons["Not Now"]
            if notNow.waitForExistence(timeout: owner == app ? 2 : 1) {
                notNow.tap()
                return
            }
        }
    }

    private func walkAccountDeletionAndCancel() {
        let open = app.buttons["openAccountDeletion"]
        if !open.waitForExistence(timeout: 10) {
            screenshot("failure-account")
            XCTFail("no Delete account button\n\(app.debugDescription)")
            return
        }
        wait(open, "isEnabled == true")
        reveal(open)
        open.tap()
        let email = app.textFields["deletionEmail"]
        // On a small iPhone the fields are below "What happens".
        for _ in 0..<5 where !email.exists { app.swipeUp(velocity: .slow) }
        guard require(email, "deletion-email") else { return }
        if !email.isHittable { app.swipeUp(velocity: .slow) }
        email.tap()
        email.typeText("alex@example.com")
        let password = app.secureTextFields["deletionPassword"]
        // The list makes the password row only once it scrolls in.
        for _ in 0..<4 where !(password.exists && password.isHittable) { app.swipeUp(velocity: .slow) }
        guard require(password, "deletion-password") else { return }
        password.tap()
        password.typeText("not-a-real-password")
        let confirm = app.buttons["confirmDeletion"]
        if !confirm.isHittable { app.swipeUp() }
        wait(confirm, "isEnabled == true")
        app.buttons["cancelDeletion"].tap()
        XCTAssertTrue(email.waitForNonExistence(timeout: 5), "the deletion sheet should close")
        dismissSavePasswordPrompt()
        XCTAssertTrue(open.exists, "still on the Account page: nothing was deleted")
    }

    // MARK: Reduce Motion

    func testReduceMotionConnectAndDisconnect() {
        launch(["-UITestReduceMotion"])
        let hero = app.switches["connectControl"]
        hero.tap()
        wait(hero, "value BEGINSWITH 'Connected'", timeout: 15)
        openTab(1, marker: peersMarker)
        XCTAssertTrue(text("nyc-exit").waitForExistence(timeout: 5))
        openTab(0, marker: homeMarker)
        hero.tap()
        wait(hero, "value BEGINSWITH 'Disconnected'", timeout: 10)
    }

    // MARK: Text size and density

    /// Home's hero, its four tiles and the first This iPhone row (the VPN
    /// address) show above the tab bar without scrolling (an iPhone SE at
    /// the default size is the tightest case). Sharing (local access, the
    /// exit-node offer) sits below the fold on an SE by design
    /// (ios/UI_REDESIGN.md section 4.2).
    private func assertHomeFitsAboveTabBar(file: StaticString = #filePath, line: UInt = #line) {
        wait(homeMarker, "value BEGINSWITH 'Connected'", file: file, line: line)
        XCTAssertTrue(id("vpnAddressRow").waitForExistence(timeout: 10), file: file, line: line)
        sleep(1)
        let tabBarTop = app.tabBars.firstMatch.frame.minY
        XCTAssertGreaterThan(tabBarTop, 0, "no tab bar", file: file, line: line)
        let items: [(String, XCUIElement)] = [
            ("connect control", homeMarker),
            ("direct tile", app.buttons["tileDirect"]),
            ("relayed tile", app.buttons["tileRelayed"]),
            ("exit node tile", app.buttons["exitNodeRow"]),
            ("devices tile", app.buttons["tileDevices"]),
            ("VPN address", id("vpnAddressRow")),
        ]
        for (name, element) in items {
            XCTAssertTrue(element.exists, "\(name) is not on screen without scrolling", file: file, line: line)
            XCTAssertLessThanOrEqual(element.frame.maxY, tabBarTop,
                                     "\(name) (maxY \(element.frame.maxY)) is under the tab bar (\(tabBarTop))",
                                     file: file, line: line)
        }
    }

    func testHomeFitsAtDefaultSize() {
        launch(["-UITestLight"], connected: true)
        assertHomeFitsAboveTabBar()
    }

    /// The app caps Dynamic Type at the default size (DesignScale.maxTypeSize):
    /// a larger setting lays out exactly like the default.
    func testDynamicTypeXXLIsCapped() { walkAtTextSize("UICTContentSizeCategoryXXL", prefix: "xxl") }

    /// The largest accessibility size, beyond XXL: capped the same way.
    func testDynamicTypeAccessibilityXXLIsCapped() {
        walkAtTextSize("UICTContentSizeCategoryAccessibilityXXL", prefix: "ax-xxl")
    }

    private func walkAtTextSize(_ category: String, prefix: String) {
        launch(["-UIPreferredContentSizeCategoryName", category, "-UITestLight"], connected: true)
        XCTAssertTrue(homeMarker.isHittable)
        assertHomeFitsAboveTabBar()
        screenshot("\(prefix)-1-home")
        reveal(app.switches["offerToggle"])
        openTab(1, marker: peersMarker)
        reveal(text("nyc-exit"))
        screenshot("\(prefix)-2-peers")
        openTab(2, marker: consoleMarker)
        screenshot("\(prefix)-3-console")
        reveal(app.buttons["console-account"])
        app.buttons["console-account"].tap()
        _ = app.navigationBars.firstMatch.waitForExistence(timeout: 5)
        reveal(app.buttons["openAccountDeletion"])
        back()
        openTab(3, marker: settingsMarker)
        screenshot("\(prefix)-4-settings")
    }

    // MARK: Arabic (right to left)

    func testArabicRightToLeft() {
        launch(["-UITestLight"], language: "ar", connected: true)
        // Right to left: the first tab (Home) sits at the right end.
        let tabs = app.tabBars.buttons
        XCTAssertGreaterThanOrEqual(tabs.count, 4)
        let buttons = (0..<tabs.count).map { tabs.element(boundBy: $0) }
        let selected = buttons.first(where: \.isSelected)
        XCTAssertNotNil(selected, "no selected tab")
        let rightmost = buttons.map(\.frame.midX).max() ?? 0
        XCTAssertEqual(selected?.frame.midX ?? 0, rightmost, accuracy: 1, "Home should be the rightmost tab")
        openTab(1, marker: peersMarker)
        XCTAssertTrue(text("nyc-exit").waitForExistence(timeout: 5))
        openTab(2, marker: consoleMarker)
        app.buttons["console-account"].tap()
        walkAccountDeletionAndCancel()
        back()
        openTab(3, marker: settingsMarker)
        openTab(0, marker: homeMarker)
        homeMarker.tap()
        wait(homeMarker, "value != ''", timeout: 10)
    }

    // MARK: Screenshots: each tab in light, dark and Arabic

    func testScreenshotsLight() { shootTabs(prefix: "light", extra: ["-UITestLight"]) }
    func testScreenshotsDark() { shootTabs(prefix: "dark", extra: ["-UITestDark"]) }
    func testScreenshotsArabic() { shootTabs(prefix: "arabic", extra: ["-UITestLight"], language: "ar") }

    private func shootTabs(prefix: String, extra: [String], language: String = "en") {
        launch(extra, language: language, connected: true)
        // Let the first status, the gateway latency and the console counts land.
        XCTAssertTrue(id("vpnAddressRow").waitForExistence(timeout: 10))
        wait(app.buttons["tileDevices"], "label CONTAINS '6'", timeout: 10)
        sleep(2)
        screenshot("\(prefix)-1-home")
        app.buttons["exitNodeRow"].tap()
        XCTAssertTrue(app.buttons["exit-10.255.0.2"].waitForExistence(timeout: 5))
        sleep(2)
        screenshot("\(prefix)-1b-exit-nodes")
        closeSheet("exitSheetClose")
        app.buttons["homeSearch"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.typeText("10.255.0.")
        sleep(2)
        screenshot("\(prefix)-1c-search")
        // Ending the search (the field's close button) closes the sheet.
        endSearchSheet()
        openTab(1, marker: peersMarker)
        XCTAssertTrue(text("nyc-exit").waitForExistence(timeout: 5))
        app.buttons["pingAll"].tap()
        wait(app.buttons["pingAll"], "isEnabled == true", timeout: 15)
        sleep(1)
        screenshot("\(prefix)-2-peers")
        text("home-router").tap()
        let pingOne = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", language == "en" ? "Ping" : ""))
            .firstMatch
        if language == "en", pingOne.waitForExistence(timeout: 5) {
            pingOne.tap()
            sleep(2)
        } else {
            sleep(1)
        }
        screenshot("\(prefix)-2b-peer-detail")
        back()
        openTab(2, marker: consoleMarker)
        wait(app.buttons["consoleTileDevices"], "label CONTAINS '6'", timeout: 10)
        sleep(1)
        screenshot("\(prefix)-3-console")
        consoleMarker.tap()
        XCTAssertTrue(text("SSH session on home-router").waitForExistence(timeout: 10))
        screenshot("\(prefix)-3b-console-overview")
        back()
        openTab(3, marker: settingsMarker)
        sleep(1)
        screenshot("\(prefix)-4-settings")
    }

    // MARK: The redesign's states

    /// Home's tiles open the Peers tab filtered, and the Devices tile the
    /// console's device list.
    func testTilesOpenFilteredPeersAndDevices() {
        launch(["-UITestLight"], connected: true)
        wait(app.buttons["tileDirect"], "label CONTAINS '4' OR label CONTAINS '3'", timeout: 10)
        app.buttons["tileRelayed"].tap()
        require(peersMarker, "peers")
        XCTAssertTrue(text("paris-vps").waitForExistence(timeout: 5))
        XCTAssertFalse(text("alex-macbook").exists, "relayed only")
        let filter = app.segmentedControls["peersFilter"]
        require(filter, "filter")
        filter.buttons.element(boundBy: 1).tap()
        XCTAssertTrue(text("alex-macbook").waitForExistence(timeout: 5))
        XCTAssertFalse(text("paris-vps").exists, "direct only")
        filter.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(text("paris-vps").waitForExistence(timeout: 5))
        openTab(0, marker: homeMarker)
        scrollToTop()
        app.buttons["tileDevices"].tap()
        XCTAssertTrue(app.navigationBars["Devices"].waitForExistence(timeout: 10))
        XCTAssertTrue(text("Alex's iPhone").waitForExistence(timeout: 10))
    }

    /// Home's search finds a peer and an account device; a peer opens its
    /// detail in the Peers tab.
    func testHomeSearch() {
        launch(["-UITestLight"], connected: true)
        XCTAssertTrue(id("vpnAddressRow").waitForExistence(timeout: 10))
        app.buttons["homeSearch"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.typeText("nas")
        XCTAssertTrue(app.staticTexts["Devices in your account"].waitForExistence(timeout: 10))
        let peer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'nas'")).firstMatch
        require(peer, "search result")
        peer.tap()
        XCTAssertTrue(app.navigationBars["nas"].waitForExistence(timeout: 10), "the peer opens in the Peers tab")
    }

    /// Each attention card: the VPN configuration to allow, an error with
    /// Try again, no internet, an offline exit node, the console signed out.
    func testAttentionCards() {
        launch(["-UITestLight", "-UITestNoVPNConfig"])
        require(app.buttons["allowVPN"], "allow card")
        assertCardFits(action: app.buttons["allowVPN"], "allow card")
        screenshot("state-allow-vpn")
        app.buttons["allowVPN"].tap()
        wait(homeMarker, "value BEGINSWITH 'Connected'", timeout: 15)
        XCTAssertTrue(app.buttons["allowVPN"].waitForNonExistence(timeout: 5), "allowed: the card leaves")
        app.terminate()

        launch(["-UITestLight", "-UITestError"])
        require(app.buttons["retryLast"], "error card")
        assertCardFits(action: app.buttons["retryLast"], "error card")
        screenshot("state-error")
        app.buttons["retryLast"].tap()
        wait(homeMarker, "value BEGINSWITH 'Connected'", timeout: 15)
        XCTAssertTrue(id("attentionCard").waitForNonExistence(timeout: 5), "the retry worked: no card")
        app.terminate()

        launch(["-UITestLight", "-UITestNoInternet"], connected: true)
        require(text("Wantastic reconnects by itself"), "no internet card")
        assertCardFits(action: nil, "no internet card")
        screenshot("state-no-internet")
        app.terminate()

        launch(["-UITestLight", "-UITestExitDown"], connected: true)
        require(app.buttons["chooseAnotherExit"], "exit down card")
        assertCardFits(action: app.buttons["chooseAnotherExit"], "exit down card")
        screenshot("state-exit-down")
        app.buttons["chooseAnotherExit"].tap()
        require(app.buttons["exit-none"], "exit sheet")
        app.buttons["exit-none"].tap()
        wait(app.buttons["exit-none"], "isSelected == true", timeout: 10)
        closeSheet("exitSheetClose")
        XCTAssertTrue(app.buttons["chooseAnotherExit"].waitForNonExistence(timeout: 10))
        app.terminate()

        launch(["-UITestLight", "-UITestConsoleSignedOut"], connected: true)
        require(app.buttons["consoleSignIn"], "console card")
        wait(app.buttons["tileDevices"], "label CONTAINS 'Sign in to see'")
        assertCardFits(action: app.buttons["consoleSignIn"], "console card")
        screenshot("state-console-signed-out")
        app.buttons["consoleSignIn"].tap()
        require(app.buttons["consoleSignInSubmit"], "console sign-in")
        screenshot("state-console-sign-in")
        openTab(0, marker: homeMarker)
        app.buttons["attentionDismiss"].tap()
        XCTAssertTrue(app.buttons["consoleSignIn"].waitForNonExistence(timeout: 5), "dismissed")
    }

    /// An attention card on an SE without scrolling: its action (44 pt) and
    /// "Get help" both hittable and clear of the tab bar.
    private func assertCardFits(action: XCUIElement?, _ name: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        let help = app.buttons.matching(identifier: "getHelp").firstMatch
        require(help, name + " help", file: file, line: line)
        let tabBarTop = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : app.windows.firstMatch.frame.maxY
        var buttons = [("Get help", help)]
        if let action { buttons.append(("action", action)) }
        for (label, button) in buttons {
            XCTAssertTrue(button.isHittable, "\(name): \(label) is not hittable", file: file, line: line)
            XCTAssertLessThanOrEqual(button.frame.maxY, tabBarTop,
                                     "\(name): \(label) (maxY \(button.frame.maxY)) is under the tab bar (\(tabBarTop))",
                                     file: file, line: line)
            XCTAssertEqual(button.frame.height, 44, accuracy: 4,
                           "\(name): \(label) is \(button.frame.height) pt tall", file: file, line: line)
        }
        XCTAssertEqual(help.label, "Get help", file: file, line: line)
    }

    /// Disconnected Home: the Connect capsule is the one prominent control.
    func testDisconnectedHome() {
        launch(["-UITestLight"])
        wait(homeMarker, "value BEGINSWITH 'Disconnected'")
        wait(app.buttons["tileDirect"], "label CONTAINS '—'")
        wait(app.buttons["exitNodeRow"], "label CONTAINS 'Connect to choose'")
        screenshot("state-disconnected")
        openTab(1, marker: app.buttons["peersConnect"])
        screenshot("state-peers-disconnected")
    }

    /// First run: the data declaration, then sign-in (no claim wait in the
    /// fixtures).
    func testOnboardingScreens() {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixtures", "-UITestOnboarding", "-UITestLight", "-AppleLanguages", "(en)",
                               "-AppleLocale", "en_US"]
        app.launch()
        self.app = app
        let proceed = app.buttons["declarationContinue"]
        require(proceed, "declaration", timeout: 20)
        screenshot("01-data-declaration")
        proceed.tap()
        require(app.buttons["signInBrowser"], "sign-in", timeout: 10)
        screenshot("02-sign-in")
        app.terminate()

        // Sign-in's blocked state ("shared storage is not available") offers
        // Get help.
        app.launchArguments += ["-UITestNoStorage"]
        app.launch()
        require(app.buttons["declarationContinue"], "declaration again", timeout: 20)
        app.buttons["declarationContinue"].tap()
        require(text("shared storage is not available"), "no storage error")
        let help = app.buttons.matching(identifier: "getHelp").firstMatch
        require(help, "sign-in help")
        XCTAssertTrue(help.isHittable)
        XCTAssertFalse(app.buttons["signInBrowser"].exists, "no sign-in without storage")
        screenshot("03-sign-in-no-storage")
    }
}
