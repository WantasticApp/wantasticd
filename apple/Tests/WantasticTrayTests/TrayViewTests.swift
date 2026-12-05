import Foundation
import Testing
import WantasticControl
@testable import WantasticTray

// Ports of pkg/runner/tray_view_test.go. Every derivation is given English
// explicitly, as the Go tests force it in TestMain.
private let en = TrayStrings.english
private let fs = String(figureSpace)

@Test func deriveTrayViewStates() {
    let v0 = deriveTrayView(nil, GatewayLatency(), en)
    #expect(v0.state == .daemonDown && !v0.toggleEnabled && v0.latency == "Latency: —")

    let down = StatusResponse(running: true, deviceRunning: false)
    // A stale measurement never shows while the tunnel is down.
    let v1 = deriveTrayView(down, GatewayLatency(measured: true, replied: true, ms: 12), en)
    #expect(v1.state == .disconnected && v1.toggleTitle == "Connect" && v1.toggleEnabled && v1.latency == "Latency: —")

    var up = StatusResponse(
        running: true, deviceRunning: true, ips: ["10.255.255.44/32"],
        rxBytes: 3 << 20, txBytes: 1 << 20,
        peers: [
            PeerInfo(publicKey: "srv"),
            PeerInfo(assignedIP: "10.255.255.36", endpoint: "1.2.3.4:5", isP2P: true, p2pState: "established"),
            PeerInfo(assignedIP: "10.255.255.38", isP2P: true, p2pState: "failed"),
        ],
        serverEndpoint: "172.239.44.171:51820", uptimeSec: 3700)
    let v = deriveTrayView(up, GatewayLatency(measured: true, replied: true, ms: 23.4), en)
    #expect(v.state == .connected && v.toggleTitle == "Disconnect" && v.address == "IP: —")
    let wantTraffic = "Traffic: ↓ " + trayBytes(3 << 20) + "  ↑ " + trayBytes(1 << 20)
    #expect(v.latency == "Latency: 23 ms")
    #expect(v.traffic == wantTraffic)
    #expect(v.peersTitle == "Peers: 1 direct, 1 relay")
    #expect(v.details == "Up 1h01m · server 172.239.44.171:51820")
    #expect(deriveTrayView(up, GatewayLatency(), en).latency == "Latency: —")
    #expect(deriveTrayView(up, GatewayLatency(measured: true), en).latency == "Latency: no reply")

    up.exitNodeState = ExitNodeStatus(using: ExitUse(ip: "10.255.255.36", hostname: "mini", state: "active"))
    let ve = deriveTrayView(up, GatewayLatency(measured: true, replied: true, ms: 40), en)
    #expect(ve.state == .exitActive && ve.header.contains("mini") && ve.latency == "Latency: 40 ms")
}

@Test func heroStatus() {
    var st = StatusResponse(running: true, deviceRunning: true)
    let connected = deriveTrayView(st, GatewayLatency(), en)
    #expect(trayHeroStatus(connected, st, tunnelAction: "", exitTarget: "", exitIP: "", en) == ("Connected", .connected))
    let disconnecting = en("toggle.disconnecting")
    #expect(trayHeroStatus(connected, st, tunnelAction: disconnecting, exitTarget: "", exitIP: "", en)
        == (disconnecting, .progress))

    st.exitNodeState = ExitNodeStatus(using: ExitUse(ip: "10.0.0.2", hostname: "office", state: "pending"))
    #expect(trayHeroStatus(deriveTrayView(st, GatewayLatency(), en), st, tunnelAction: "", exitTarget: "office",
                           exitIP: "10.0.0.2", en) == ("Connecting to office…", .progress))
    st.exitNodeState?.using?.state = "active"
    #expect(trayHeroStatus(deriveTrayView(st, GatewayLatency(), en), st, tunnelAction: "", exitTarget: "office",
                           exitIP: "10.0.0.2", en) == ("Connected through office", .connected))
    #expect(trayHeroStatus(deriveTrayView(st, GatewayLatency(), en), st, tunnelAction: "", exitTarget: "other",
                           exitIP: "10.0.0.3", en) == ("Connecting to other…", .progress))
    st.deviceRunning = false
    #expect(trayHeroStatus(deriveTrayView(st, GatewayLatency(), en), st, tunnelAction: "", exitTarget: "",
                           exitIP: "", en) == ("Disconnected", .disconnected))
}

@Test func trayBytesFormat() {
    let cases: [(UInt64, String)] = [
        (0, fs + fs + fs + fs + "0 B"), // mantissa right-aligned in a 5-wide field
        (512, fs + fs + "512 B"), // exact bytes, no decimal
        (999, fs + fs + "999 B"),
        (1000, fs + fs + "1.0 kB"),
        (1500, fs + fs + "1.5 kB"),
        (1_000_000, fs + fs + "1.0 MB"),
        (1_000_000_000, fs + fs + "1.0 GB"),
        (3_500_000_000, fs + fs + "3.5 GB"),
        (999_999, fs + fs + "1.0 MB"),
        (2_000_000_000_000, fs + fs + "2.0 TB"),
        (18_000_000_000_000_000_000, fs + "18.0 EB"),
    ]
    for (n, want) in cases {
        #expect(trayBytes(n) == want, "trayBytes(\(n))")
    }
}

@Test func peerEntriesDirectFirstWithLatency() {
    let now = Date(timeIntervalSince1970: 10_000)
    let peers = [
        PeerInfo(publicKey: "server"),
        PeerInfo(assignedIP: "10.0.0.2", hostname: "relay-box", isP2P: true, p2pState: "failed"),
        PeerInfo(assignedIP: "10.0.0.3", endpoint: "1.2.3.4:5", isP2P: true, p2pState: "established",
                 lastHandshake: 10_000 - 21),
    ]
    let got = buildPeerMenuEntries(peers, latency: [
        "10.0.0.3": PingResult(ip: "10.0.0.3", received: 3, avgMs: 171.4),
        "10.0.0.2": PingResult(ip: "10.0.0.2"),
    ], now: now, en)
    #expect(got.count == 2, "server must not be listed")
    #expect(got[0].title == "( ● 10.0.0.3 · direct · 171 ms )")
    #expect(got[0].vpnIP == "10.0.0.3" && got[0].publicIP == "1.2.3.4")
    #expect(got[0].detail.contains("Handshake 21s ago") && got[0].tooltip == en("peer.tooltip"))
    #expect(got[1].title == "( ◌ relay-box · relay · no reply )")
    #expect(got[1].vpnIP == "10.0.0.2" && got[1].publicIP == "")
}

@Test func pingSummaryLine() {
    let pr = PingResponse(results: [PingResult(received: 3, avgMs: 100), PingResult(received: 3, avgMs: 200), PingResult()])
    #expect(pingSummary(pr, en) == "Ping: 2/3 peers answered · avg 150 ms")
    #expect(pingSummary(PingResponse(), en) == "Ping: no peers to ping")
    #expect(pingSummary(PingResponse(results: [PingResult()]), en) == "Ping: 0/1 peers answered")
    #expect(pingSummary(nil, error: "tunnel not running", en) == "Ping failed: tunnel not running")
}

@Test func trayIconShape() {
    // Every state has a colour; the logo's top is filled, the corner empty.
    for s in TrayState.allCases {
        #expect(trayStateColors[s] != nil, "state \(s)")
    }
    #expect(insidePolygon(0.5, 0.25, trayLogo))
    #expect(!insidePolygon(0.0, 0.0, trayLogo))
}

@Test func trayViewNotSignedIn() {
    let st = StatusResponse(claim: ClaimStatus(url: "https://wantastic.app/claim?key=abc", publicKey: "abc"))
    let v = deriveTrayView(st, GatewayLatency(), en)
    #expect(v.state == .notSignedIn && v.loginURL == st.claim?.url && !v.toggleEnabled)
    #expect(deriveExitMenu(st, en).offerTooltip == "Log in first")
    #expect(deriveTrayView(StatusResponse(running: true, deviceRunning: true), GatewayLatency(), en).loginURL == "")
}

/// Signed out, the menu is the header, the sign-in card with its link,
/// Account, More and Quit: nothing that needs a session, and no switch.
@Test func signedOutRootRows() {
    let st = StatusResponse(running: true, claim: ClaimStatus(url: "https://wantastic.app/claim?key=abc", publicKey: "abc"))
    let v = deriveTrayView(st, GatewayLatency(), en)
    #expect(traySignedOut(v) && !trayHeaderShowsToggle(v))
    #expect(trayRootRows(v) == [.header, .statsSeparator, .signInCard, .loginBrowser, .controlsSeparator, .account,
                                .moreSeparator, .more, .quit])

    // A claim without its link yet: no card, and still one separator at a time.
    var noLink = v
    noLink.loginURL = ""
    #expect(trayRootRows(noLink) == [.header, .statsSeparator, .account, .moreSeparator, .more, .quit])
}

/// Every other state keeps the signed-in layout: all rows but the sign-in pair.
@Test(arguments: [
    StatusResponse?.none,
    StatusResponse(running: true, deviceRunning: false),
    StatusResponse(running: true, deviceRunning: true),
    StatusResponse(running: true, deviceRunning: true,
                   exitNodeState: ExitNodeStatus(using: ExitUse(ip: "10.0.0.5", hostname: "mini", state: "active"))),
])
func signedInRootRowsUnchanged(_ st: StatusResponse?) {
    let v = deriveTrayView(st, GatewayLatency(), en)
    #expect(!traySignedOut(v) && trayHeaderShowsToggle(v))
    #expect(trayRootRows(v) == [.header, .exitNode, .statsSeparator, .address, .latency, .traffic, .controlsSeparator,
                                .exitOffer, .localNetwork, .account, .peersSeparator, .peers, .ping, .pingResult,
                                .moreSeparator, .more, .quit])
}

// The tunnel-up-but-offline state: driven by the core's hub handshake facts
// (menu open or not) and by consecutive unanswered gateway probes while the
// menu is open.
@Test(arguments: hubCases)
func trayViewHubReachability(_ c: HubCase) {
    let v = deriveTrayView(c.st, c.lat, en)
    #expect(v.state == c.want, "\(c.name)")
    #expect(v.header == c.header, "\(c.name)")
    #expect(v.details == c.details, "\(c.name)")
    #expect(v.latency == c.latencyRow, "\(c.name)")
    #expect(v.toggleEnabled && v.toggleTitle == "Disconnect" && tunnelUp(v.state),
            "\(c.name): an up tunnel must offer Disconnect")
    if v.state == .noInternet {
        #expect(v.tooltip.contains("no internet"), "\(c.name)")
    }
}

struct HubCase: Sendable, CustomTestStringConvertible {
    var name: String
    var st: StatusResponse
    var lat: GatewayLatency
    var want: TrayState
    var header: String
    var details: String
    var latencyRow: String
    var testDescription: String { name }
}

private func hubStatus(_ reachable: Bool?, _ last: Int64, _ age: Int64, exit: Bool) -> StatusResponse {
    var st = StatusResponse(running: true, deviceRunning: true, ips: ["10.255.255.44/32"],
                            serverEndpoint: "172.239.44.171:51820", uptimeSec: 3700,
                            hubLastHandshake: last, hubHandshakeAgeSec: age, hubReachable: reachable)
    if exit { st.exitNodeState = ExitNodeStatus(using: ExitUse(ip: "10.255.255.36", hostname: "mini", state: "active")) }
    return st
}

private let replied = GatewayLatency(measured: true, replied: true, ms: 23)
private let upDetails = "Up 1h01m · server 172.239.44.171:51820"

let hubCases: [HubCase] = [
    HubCase(name: "fresh handshake", st: hubStatus(true, 1000, 30, exit: false), lat: GatewayLatency(), want: .connected,
            header: "● Connected", details: upDetails, latencyRow: "Latency: —"),
    HubCase(name: "fresh handshake, gateway replies", st: hubStatus(true, 1000, 30, exit: false), lat: replied,
            want: .connected, header: "● Connected", details: upDetails, latencyRow: "Latency: 23 ms"),
    HubCase(name: "stale handshake", st: hubStatus(false, 1000, 250, exit: false), lat: GatewayLatency(),
            want: .noInternet, header: "○ No internet · reconnecting…",
            details: "No answer from the server for 4m10s · server 172.239.44.171:51820", latencyRow: "Latency: —"),
    HubCase(name: "stale handshake beats exit node", st: hubStatus(false, 1000, 250, exit: true), lat: GatewayLatency(),
            want: .noInternet, header: "○ No internet · reconnecting…",
            details: "No answer from the server for 4m10s · server 172.239.44.171:51820", latencyRow: "Latency: —"),
    HubCase(name: "never handshaked", st: hubStatus(false, 0, -1, exit: false), lat: GatewayLatency(),
            want: .noInternet, header: "○ Connecting…",
            details: "Waiting for the server to answer · server 172.239.44.171:51820", latencyRow: "Latency: —"),
    // One lost echo is not enough to downgrade.
    HubCase(name: "gateway one miss", st: hubStatus(true, 1000, 30, exit: false),
            lat: GatewayLatency(measured: true, misses: 1), want: .connected, header: "● Connected",
            details: upDetails, latencyRow: "Latency: no reply"),
    HubCase(name: "gateway no reply twice", st: hubStatus(true, 1000, 30, exit: false),
            lat: GatewayLatency(measured: true, misses: 2), want: .noInternet,
            header: "○ No internet · reconnecting…", details: upDetails, latencyRow: "Latency: no reply"),
    // Recovery is immediate: one reply (misses reset) and a fresh handshake.
    HubCase(name: "recovered", st: hubStatus(true, 1100, 2, exit: false), lat: replied, want: .connected,
            header: "● Connected", details: upDetails, latencyRow: "Latency: 23 ms"),
    HubCase(name: "recovered via exit", st: hubStatus(true, 1100, 2, exit: true), lat: replied, want: .exitActive,
            header: "● Connected through mini", details: upDetails, latencyRow: "Latency: 23 ms"),
    // An older core does not report reachability: never downgrade on it.
    HubCase(name: "old daemon", st: hubStatus(nil, 0, 0, exit: false), lat: GatewayLatency(), want: .connected,
            header: "● Connected", details: upDetails, latencyRow: "Latency: —"),
]

@Test func connectionTimeUsesCurrentTunnel() {
    let now = Date(timeIntervalSince1970: 10_000)
    var st = StatusResponse(tunnelStartedAt: 6_370, uptimeSec: 999_999)
    #expect(trayConnectionTime("Connected", st, now: now) == "Connected  (1h00m)")
    st.tunnelStartedAt = 9_990
    #expect(trayConnectionTime("Connected", st, now: now) == "Connected  (10s)")
}
