import Testing
import WantasticControl
@testable import WantasticTray

// Ports of pkg/runner/tray_exit_menu_test.go.
private let en = TrayStrings.english

@Test func deriveExitMenuNoDaemon() {
    var m = deriveExitMenu(nil, en)
    #expect(!m.offerEnabled && !m.useEnabled && m.noneChecked && m.items.isEmpty)
    m = deriveExitMenu(StatusResponse(running: true), en) // older core
    #expect(!m.offerEnabled && !m.useEnabled && !m.offerTooltip.isEmpty)
}

@Test func deriveExitMenuActive() {
    let st = StatusResponse(running: true, exitNodeState: ExitNodeStatus(
        supported: true, clientSupported: true,
        using: ExitUse(ip: "10.255.255.36", hostname: "mini", state: "active", path: "direct"),
        candidates: [
            ExitCandidate(ip: "10.255.255.36", hostname: "mini", path: "direct", offers: "yes", online: true),
            ExitCandidate(ip: "10.255.255.50", path: "relay", offers: "unknown", online: true),
            ExitCandidate(ip: "10.255.255.60", path: "direct", offers: "no", online: true),
            ExitCandidate(ip: "10.255.255.70", path: "relay", offers: "yes", online: false),
        ]))
    let m = deriveExitMenu(st, en)
    #expect(m.header == "Exit node: mini (direct)" && !m.noneChecked && m.offerEnabled && !m.offerChecked)
    let want = [
        ExitMenuItem(ip: "10.255.255.36", title: "mini (10.255.255.36) · direct, offers exit", checked: true, enabled: true),
        ExitMenuItem(ip: "10.255.255.50", title: "10.255.255.50 · relay", enabled: true),
        ExitMenuItem(ip: "10.255.255.60", title: "10.255.255.60 · direct, not an exit", enabled: false),
        ExitMenuItem(ip: "10.255.255.70", title: "10.255.255.70 · offline, offers exit", enabled: false),
    ]
    #expect(m.items.count == want.count)
    for (g, w) in zip(m.items, want) {
        #expect(g.ip == w.ip && g.title == w.title && g.checked == w.checked && g.enabled == w.enabled && !g.tooltip.isEmpty,
                "item \(w.ip): got \(g)")
    }
}

@Test func deriveExitMenuUnsupportedAndOffering() {
    var m = deriveExitMenu(StatusResponse(running: true, exitNodeState: ExitNodeStatus(
        unsupportedReason: "exit-node NAT is not supported on this platform", clientSupported: true)), en)
    #expect(!m.offerEnabled && !m.offerTooltip.isEmpty && m.useEnabled)
    m = deriveExitMenu(StatusResponse(running: true, exitNodeState: ExitNodeStatus(
        supported: true, offering: true, users: [ExitUser(ip: "10.255.255.44")], clientSupported: true)), en)
    #expect(m.offerChecked && m.header == "Exit node: sharing this device" && m.offerTooltip == "In use by 1 peer(s)")
    m = deriveExitMenu(StatusResponse(running: true, exitNodeState: ExitNodeStatus(
        supported: true, clientSupported: true, using: ExitUse(ip: "10.255.255.36", state: "standby", path: "relay"))), en)
    #expect(m.header == "Exit node: 10.255.255.36 (standby)")
}

@Test func exitLatency() {
    let s = ExitMenuState(items: [ExitMenuItem(ip: "10.0.0.2", title: "a"), ExitMenuItem(ip: "10.0.0.3", title: "b"),
                                  ExitMenuItem(ip: "10.0.0.4", title: "c")])
    let got = withExitLatency(s, [
        "10.0.0.2": PingResult(sent: 1, received: 1, avgMs: 12.4),
        "10.0.0.3": PingResult(sent: 1),
    ], en)
    #expect(got.items.map(\.title) == ["a · 12 ms", "b · no reply", "c"])
    #expect(s.items[0].title == "a", "withExitLatency changed its input")
}

@Test func deriveExitMenuTunnelDown() {
    // The core runs in the tunnel extension: with the tunnel down the rows
    // keep the last known settings but cannot be changed.
    let es = ExitNodeStatus(supported: true, offering: true, clientSupported: true,
                            candidates: [ExitCandidate(ip: "10.0.0.2", hostname: "mini", path: "direct",
                                                       offers: "yes", online: true)])
    let st = StatusResponse(running: true, exitNodeState: es)
    let m = deriveExitMenu(st, tunnelRunning: false, en)
    #expect(m.offerChecked && !m.offerEnabled && !m.useEnabled && !m.noneEnabled)
    #expect(m.offerTooltip == "Connect first" && m.useTooltip == "Connect first")
    #expect(m.items.allSatisfy { !$0.enabled })
    #expect(deriveExitMenu(st, en).offerEnabled, "enabled while the tunnel runs")
    // Not signed in still says so.
    let claim = StatusResponse(running: true, claim: ClaimStatus(url: "u"))
    #expect(deriveExitMenu(claim, tunnelRunning: false, en).offerTooltip == "Log in first")
    // Before any read the empty exit state does not claim an old core.
    let fresh = StatusResponse(running: true, exitNodeState: ExitNodeStatus())
    #expect(deriveExitMenu(fresh, tunnelRunning: false, en).offerTooltip == "Connect first")
}
