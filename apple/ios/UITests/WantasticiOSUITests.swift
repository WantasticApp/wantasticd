import XCTest

/// Walks the iOS app over its Debug fixtures (`-UITestFixtures`: a fake
/// tunnel with 8 peers and 3 exit nodes, and a signed-in console with fake
/// data; ios/App/Support/UITestFixtures.swift). Nothing reaches the network,
/// the Keychain or the system VPN configuration.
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
        tabButton(index).tap()
        if !marker.waitForExistence(timeout: 3) {
            // A right-to-left tab bar may list its buttons the other way round.
            tabButton(3 - index).tap()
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
        app.navigationBars.buttons.element(boundBy: 0).tap()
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

        // Exit node: choose nyc-exit, see it in use, then stop using it.
        let exitRow = app.buttons["exitNodeRow"]
        reveal(exitRow)
        exitRow.tap()
        let nyc = app.buttons["exit-10.255.0.2"]
        XCTAssertTrue(nyc.waitForExistence(timeout: 5))
        wait(nyc, "isEnabled == true")
        XCTAssertFalse(app.buttons["exit-10.255.0.8"].isEnabled, "an offline exit node must not be choosable")
        nyc.tap()
        wait(nyc, "isSelected == true", timeout: 10)
        back()
        wait(exitRow, "label CONTAINS 'nyc-exit'", timeout: 10)
        scrollToTop()
        wait(hero, "value CONTAINS 'nyc-exit'", timeout: 10)
        reveal(exitRow)
        exitRow.tap()
        let none = app.buttons["exit-none"]
        XCTAssertTrue(none.waitForExistence(timeout: 5))
        none.tap()
        wait(none, "isSelected == true", timeout: 10)
        back()
        scrollToTop()
        wait(hero, "value BEGINSWITH 'Connected'", timeout: 10)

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
        app.buttons["console-billing"].tap()
        XCTAssertTrue(text("Standard").waitForExistence(timeout: 10))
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
    private func walkAccountDeletionAndCancel() {
        let open = app.buttons["openAccountDeletion"]
        if !open.waitForExistence(timeout: 10) {
            screenshot("failure-account")
            XCTFail("no Delete account button\n\(app.debugDescription)")
            return
        }
        wait(open, "isEnabled == true")
        open.tap()
        let email = app.textFields["deletionEmail"]
        // On a small iPhone the fields are below "What happens".
        for _ in 0..<5 where !email.exists { app.swipeUp(velocity: .slow) }
        guard require(email, "deletion-email") else { return }
        if !email.isHittable { app.swipeUp(velocity: .slow) }
        email.tap()
        email.typeText("alex@example.com")
        let password = app.secureTextFields["deletionPassword"]
        password.tap()
        password.typeText("not-a-real-password")
        let confirm = app.buttons["confirmDeletion"]
        if !confirm.isHittable { app.swipeUp() }
        wait(confirm, "isEnabled == true")
        app.buttons["cancelDeletion"].tap()
        XCTAssertTrue(email.waitForNonExistence(timeout: 5), "the deletion sheet should close")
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

    /// Home's status, This iPhone, the exit node and local access all show
    /// above the tab bar without scrolling (an iPhone SE at the default size
    /// is the tightest case).
    private func assertHomeFitsAboveTabBar(file: StaticString = #filePath, line: UInt = #line) {
        wait(homeMarker, "value BEGINSWITH 'Connected'", file: file, line: line)
        XCTAssertTrue(text("10.255.0.12").waitForExistence(timeout: 10), file: file, line: line)
        sleep(1)
        let tabBarTop = app.tabBars.firstMatch.frame.minY
        XCTAssertGreaterThan(tabBarTop, 0, "no tab bar", file: file, line: line)
        let items: [(String, XCUIElement)] = [
            ("connect control", homeMarker),
            ("VPN address", text("10.255.0.12")),
            ("exit node", app.buttons["exitNodeRow"]),
            ("local access", app.switches["localToggle"]),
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
        // Let the first status and the gateway latency land.
        XCTAssertTrue(text("10.255.0.12").waitForExistence(timeout: 10))
        sleep(2)
        screenshot("\(prefix)-1-home")
        app.buttons["exitNodeRow"].tap()
        XCTAssertTrue(app.buttons["exit-10.255.0.2"].waitForExistence(timeout: 5))
        sleep(2)
        screenshot("\(prefix)-1b-exit-nodes")
        back()
        openTab(1, marker: peersMarker)
        XCTAssertTrue(text("nyc-exit").waitForExistence(timeout: 5))
        app.buttons["pingAll"].tap()
        wait(app.buttons["pingAll"], "isEnabled == true", timeout: 15)
        sleep(1)
        screenshot("\(prefix)-2-peers")
        openTab(2, marker: consoleMarker)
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
}
