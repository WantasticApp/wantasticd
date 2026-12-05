import XCTest

/// The device pages on iPhone (MAC_MAIN_WINDOW.md section 9) over the Debug
/// fixtures: every tab, Ping from this iPhone and from the hub, Traceroute,
/// the native SSH terminal (a scripted shell: the host-key question, the
/// key row, a command), and the Screen Share / Remote Desktop fallbacks.
/// Nothing reaches the network: the check, traceroute and SSH are fixtures,
/// and the Web page and Winbox rows (which would leave the app or load the
/// device) are not tapped.
///
/// Screenshots go to $SCREENSHOT_DIR (TEST_RUNNER_SCREENSHOT_DIR) when set.
@MainActor
final class DevicePagesUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        app?.terminate()
        app = nil
    }

    // MARK: Helpers

    /// Launches straight onto a console device's page (`-UITestDevice`).
    @discardableResult
    private func launch(device: String, connected: Bool = true, language: String = "en",
                        extra: [String] = ["-UITestLight"]) -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["-UITestFixtures", "-AppleLanguages", "(\(language))",
                    "-AppleLocale", language == "ar" ? "ar_SA" : "en_US", "-UITestDevice", device]
        if connected { args.append("-UITestConnected") }
        app.launchArguments = args + extra
        app.launch()
        self.app = app
        require(id("deviceHeader"), "device header", timeout: 20)
        return app
    }

    private func id(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func text(_ fragment: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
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

    @discardableResult
    private func require(_ element: XCUIElement, _ name: String, timeout: TimeInterval = 10,
                         file: StaticString = #filePath, line: UInt = #line) -> Bool {
        if element.waitForExistence(timeout: timeout) { return true }
        screenshot("failure-" + name)
        XCTFail("missing \(name)\n\(app.debugDescription)", file: file, line: line)
        return false
    }

    private func wait(_ element: XCUIElement, _ predicate: String, timeout: TimeInterval = 10,
                      file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed, "timed out waiting for \(predicate) on \(element)", file: file, line: line)
    }

    /// Scrolls until `element` is on screen and clear of the tab bar.
    private func reveal(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let tabBarTop = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : .greatestFiniteMagnitude
        let window = app.windows.firstMatch.frame
        for _ in 0..<3 where !element.exists { app.swipeDown(velocity: .fast) }
        for _ in 0..<14 {
            if element.exists, element.isHittable, element.frame.maxY < tabBarTop - 4 { return }
            if element.exists, element.frame.midY < window.midY {
                app.swipeDown(velocity: .slow)
            } else {
                app.swipeUp(velocity: .slow)
            }
        }
        XCTAssertTrue(element.exists && element.isHittable, "could not scroll to \(element)", file: file, line: line)
    }

    private func back() {
        let button = app.navigationBars.buttons.element(boundBy: 0)
        _ = button.waitForExistence(timeout: 5)
        for _ in 0..<20 where !button.isHittable { Thread.sleep(forTimeInterval: 0.25) }
        button.tap()
    }

    /// Opens one tab row of the page, checks its title, shoots it, goes back.
    private func visitTab(_ tab: String, title: String, shot: String, marker: XCUIElement? = nil) {
        let row = app.buttons["device-tab-\(tab)"]
        reveal(row)
        row.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), "\(tab) did not open")
        if let marker { require(marker, "\(tab) content") }
        sleep(1)
        screenshot(shot)
        back()
        // Back on the page (its header may be scrolled out of the list).
        require(row, "back on the page")
    }

    // MARK: Tests

    /// The device list opens the new page (not the old detail).
    func testDevicesListOpensTheDevicePage() {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixtures", "-UITestConnected", "-UITestLight", "-AppleLanguages", "(en)",
                               "-AppleLocale", "en_US"]
        app.launch()
        self.app = app
        XCTAssertTrue(app.switches["connectControl"].waitForExistence(timeout: 20))
        app.tabBars.buttons.element(boundBy: 2).tap()
        let devices = app.buttons["console-devices"]
        require(devices, "console devices")
        devices.tap()
        let row = text("home-router")
        require(row, "home-router row")
        sleep(1)
        screenshot("devices-0-list")
        row.tap()
        require(id("deviceHeader"), "device page")
        require(app.buttons["device-tab-overview"], "overview row")
    }

    /// home-router: the header, every tab it has, the remote-access card,
    /// Ping both ways, Traceroute both targets and the SSH terminal.
    func testRouterTabsAndTools() {
        launch(device: "p3")
        // The one-shot check found SSH (the router reports no remote access).
        require(app.buttons["device-action-ssh"], "SSH button after the check")
        sleep(1)
        screenshot("devices-1-page")
        app.swipeUp(velocity: .slow)
        sleep(1)
        screenshot("devices-1b-page-sections")
        app.swipeDown(velocity: .fast)

        visitTab("overview", title: "Overview", shot: "devices-2-overview", marker: text("Daily speed test"))
        visitTab("interfaces", title: "Interfaces", shot: "devices-3-interfaces", marker: text("ether1"))
        visitTab("wifi", title: "Wi-Fi", shot: "devices-4-wifi", marker: text("Home-IoT"))
        visitTab("lan", title: "LAN", shot: "devices-5-lan", marker: text("thermostat"))
        visitTab("firewall", title: "Firewall", shot: "devices-6-firewall", marker: text("Stateful"))
        visitTab("routes", title: "Routes", shot: "devices-7-routes", marker: text("198.51.100.1"))
        visitTab("dns", title: "DNS & DHCP", shot: "devices-8-dns", marker: text("1.1.1.1"))
        visitTab("information", title: "Information", shot: "devices-9-information", marker: text("Rack 2"))

        // Remote access card: found by the check, with Check again.
        let remote = app.buttons["device-tool-remote"]
        reveal(remote)
        remote.tap()
        require(app.buttons["remote-ssh"], "remote-access card")
        require(app.buttons["remoteCheckAgain"], "check again")
        sleep(1)
        screenshot("devices-10-remote-access")
        back()

        // Ping from this iPhone (through the fixture tunnel), then from the hub.
        let ping = app.buttons["device-tool-ping"]
        reveal(ping)
        ping.tap()
        let start = app.buttons["pingStart"]
        require(start, "ping start")
        start.tap()
        require(id("pingTiles"), "ping results", timeout: 15)
        wait(start, "label == 'Start'", timeout: 15)
        sleep(1)
        screenshot("devices-11-ping-iphone")
        app.segmentedControls["pingVantage"].buttons.element(boundBy: 1).tap()
        start.tap()
        wait(start, "label == 'Start'", timeout: 15)
        sleep(1)
        screenshot("devices-12-ping-hub")
        back()

        // Traceroute through Wantastic, then the internet path.
        let trace = app.buttons["device-tool-trace"]
        reveal(trace)
        trace.tap()
        let traceStart = app.buttons["traceStart"]
        require(traceStart, "trace start")
        traceStart.tap()
        require(text("10.255.0.1"), "first hop", timeout: 10)
        wait(traceStart, "label == 'Start'", timeout: 15)
        app.segmentedControls["traceTarget"].buttons.element(boundBy: 1).tap()
        traceStart.tap()
        require(text("198.51.100.129"), "internet hops", timeout: 10)
        wait(traceStart, "label == 'Start'", timeout: 15)
        sleep(1)
        screenshot("devices-13-traceroute")
        back()

        // SSH: the connect form, the host key on first use, the shell.
        reveal(app.buttons["device-action-ssh"])
        app.buttons["device-action-ssh"].tap()
        let user = app.textFields["sshUser"]
        require(user, "ssh user")
        user.tap()
        user.typeText("admin")
        let password = app.secureTextFields["sshPassword"]
        password.tap()
        password.typeText("not-a-real-password")
        sleep(1)
        screenshot("devices-14-ssh-connect")
        app.buttons["sshConnect"].tap()
        let trust = app.buttons["hostKeyTrust"]
        require(trust, "host key prompt")
        require(id("hostKeyFingerprint"), "fingerprint")
        sleep(1)
        screenshot("devices-15-ssh-hostkey")
        trust.tap()
        let status = id("terminalStatus")
        wait(status, "label CONTAINS 'Connected'", timeout: 10)
        let terminal = id("terminal-view")
        terminal.tap()
        app.typeText("uname -a\n")
        // The accessory key row is above the keyboard.
        require(app.buttons["key-ctrl"], "key row")
        require(app.buttons["key-esc"], "esc key")
        app.buttons["key-up"].tap()
        sleep(1)
        screenshot("devices-16-ssh-terminal")
        app.buttons["terminalDone"].tap()
        let close = app.buttons["Close"]
        require(close, "close confirmation")
        close.tap()
        require(id("deviceHeader"), "back on the page after the terminal")
    }

    /// design-pc reports Remote Desktop; the simulator has no Windows App:
    /// the fallback offers the App Store, Copy address and Get help.
    func testRemoteDesktopFallback() {
        launch(device: "p8")
        let rdp = app.buttons["device-action-rdp"]
        require(rdp, "Remote Desktop button")
        sleep(1)
        screenshot("devices-17-windows-page")
        rdp.tap()
        let alert = app.alerts.firstMatch
        require(alert, "Remote Desktop fallback")
        XCTAssertTrue(alert.buttons["Get Windows App"].exists)
        XCTAssertTrue(alert.buttons["Copy address"].exists)
        XCTAssertTrue(alert.buttons["Get help"].exists)
        screenshot("devices-18-rdp-fallback")
        alert.buttons["Close"].tap()
    }

    /// alex-macbook: accounts and sessions; Screen Share without a VNC app.
    func testMacUsersAndScreenShareFallback() {
        launch(device: "p5")
        visitTab("users", title: "Users", shot: "devices-19-users", marker: text("Alex Example"))
        let vnc = app.buttons["device-action-vnc"]
        reveal(vnc)
        vnc.tap()
        let alert = app.alerts.firstMatch
        require(alert, "Screen Share fallback")
        XCTAssertTrue(alert.buttons["Copy address"].exists)
        XCTAssertTrue(alert.buttons["Get help"].exists)
        screenshot("devices-20-vnc-fallback")
        alert.buttons["Close"].tap()
    }

    /// office-5g: the Cellular tab with its carriers and GNSS.
    func testCellularTab() {
        launch(device: "p9")
        visitTab("cellular", title: "Cellular", shot: "devices-21-cellular", marker: text("Telekom.de"))
    }

    /// Disconnected: the tools explain why, with Connect and Get help.
    func testDisconnectedExplainsWhy() {
        launch(device: "p3", connected: false)
        let ssh = app.buttons["device-tool-ssh"]
        reveal(ssh)
        ssh.tap()
        let alert = app.alerts.firstMatch
        require(alert, "reason")
        XCTAssertTrue(alert.staticTexts["Connect to use remote access."].exists)
        XCTAssertTrue(alert.buttons["Connect"].exists)
        XCTAssertTrue(alert.buttons["Get help"].exists)
        screenshot("devices-22-disconnected-reason")
        alert.buttons["Close"].tap()
    }

    func testScreenshotsDarkAndArabic() {
        launch(device: "p3", extra: ["-UITestDark"])
        require(app.buttons["device-action-ssh"], "SSH button")
        sleep(1)
        screenshot("devices-dark-1-page")
        visitTab("wifi", title: "Wi-Fi", shot: "devices-dark-2-wifi", marker: text("Home-IoT"))
        app.terminate()

        launch(device: "p3", language: "ar")
        sleep(2)
        screenshot("devices-arabic-1-page")
        let overview = app.buttons["device-tab-overview"]
        reveal(overview)
        overview.tap()
        sleep(2)
        screenshot("devices-arabic-2-overview")
    }
}
