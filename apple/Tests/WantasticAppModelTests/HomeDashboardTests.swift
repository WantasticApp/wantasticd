import Foundation
import Testing
@testable import WantasticAppModel
import WantasticControl
import WantasticTray

private let en = IOSStrings("en", device: "iPhone")

private func peer(_ key: String, _ state: String, ip: String = "", handshake: Int64 = 0, p2p: Bool = true) -> PeerInfo {
    PeerInfo(publicKey: key, assignedIP: ip.isEmpty ? "10.6.0.\(key.count)" : ip, hostname: "h-" + key, isP2P: p2p,
             p2pState: state, lastHandshake: handshake)
}

private func status(peers: [PeerInfo] = [], using: ExitUse? = nil, candidates: [ExitCandidate] = []) -> StatusResponse {
    var st = StatusResponse()
    st.running = true
    st.deviceRunning = true
    st.hubReachable = true
    st.peers = peers
    var es = ExitNodeStatus()
    es.supported = true
    es.clientSupported = true
    es.using = using
    es.candidates = candidates
    st.exitNodeState = es
    return st
}

@Suite struct HomeTilesTests {
    private let peers = [
        peer("a", "established"), peer("b", "established"), peer("c", "failed"), peer("d", "trying"),
        peer("e", ""), peer("hub", "established", p2p: false), peer("a", "established"),
    ]

    @Test func countsFollowThePeersBadges() {
        let t = HomeTiles.derive(status: status(peers: peers), tunnelRunning: true, consoleSignedIn: true,
                                 devices: DeviceCounts(online: 6, total: 8), strings: en)
        #expect(t.direct.value == "2", "the hub and a duplicate key are not peers")
        #expect(t.relayed.value == "3", "a peer still trying its direct path counts as relayed")
        #expect(t.relayed.caption == "1 trying direct")
        #expect(t.exit.value == "Off" && t.exit.caption == "Not in use" && !t.exit.active)
        #expect(t.devices.value == "6" && t.devices.caption == "of 8")
    }

    @Test func dashesNeverZerosWithoutData() {
        let down = HomeTiles.derive(status: status(peers: peers), tunnelRunning: false, consoleSignedIn: true,
                                    devices: nil, strings: en)
        #expect(down.direct.value == "—" && down.relayed.value == "—" && down.relayed.caption == nil)
        #expect(down.exit.caption == "Connect to choose")
        #expect(down.devices.value == "—")
        let first = HomeTiles.derive(status: nil, tunnelRunning: true, consoleSignedIn: false, devices: nil, strings: en)
        #expect(first.direct.value == "—", "before the first status")
        #expect(first.devices.value == "—" && first.devices.caption == "Sign in to see")
    }

    @Test func exitInUseShowsOnAndItsName() {
        let st = status(using: ExitUse(ip: "10.6.0.2", hostname: "nyc-exit", state: "active"))
        let t = HomeTiles.derive(status: st, tunnelRunning: true, consoleSignedIn: true, devices: nil, strings: en)
        #expect(t.exit.value == "On" && t.exit.caption == "nyc-exit" && t.exit.active)
        #expect(t.exit.accessibilityLabel(en) == "Exit node, On, nyc-exit")
    }
}

@Suite struct HomeAttentionTests {
    private func pick(allow: Bool = false, invalid: Bool = false, error: String? = nil, state: TrayState = .connected,
                      exitDown: String? = nil, consoleOut: Bool = false, dismissed: Bool = false) -> HomeAttention? {
        HomeAttention.pick(showsAllowBanner: allow, configurationInvalid: invalid, errorMessage: error, canRetry: true,
                           trayState: state, exitDown: exitDown, consoleSignedOut: consoleOut,
                           consoleCardDismissed: dismissed)
    }

    @Test func onlyTheHighestPriorityItemShows() {
        #expect(pick(allow: true, invalid: true, error: "x", state: .noInternet, exitDown: "e", consoleOut: true) == .allowVPN)
        #expect(pick(error: "x", state: .noInternet, exitDown: "e", consoleOut: true) == .error(message: "x", canRetry: true))
        #expect(pick(state: .noInternet, exitDown: "e", consoleOut: true) == .noInternet)
        #expect(pick(exitDown: "e", consoleOut: true) == .exitDown(name: "e"))
        #expect(pick(consoleOut: true) == .consoleSignIn)
        #expect(pick(consoleOut: true, dismissed: true) == nil, "the console card stays dismissed")
        #expect(pick() == nil, "no All good card")
        #expect(pick(allow: true) == nil, "the banner needs the configuration to be missing")
    }

    @Test func exitDownWhenOfflineOrSilent() {
        let using = ExitUse(ip: "10.6.0.2", hostname: "nyc-exit", state: "active")
        let online = [ExitCandidate(ip: "10.6.0.2", hostname: "nyc-exit", path: "direct", offers: "yes", online: true)]
        let offline = [ExitCandidate(ip: "10.6.0.2", hostname: "nyc-exit", path: "direct", offers: "yes", online: false)]
        func down(_ st: StatusResponse, pings: [String: PingResult] = [:], running: Bool = true) -> String? {
            let picker = ExitPickerState.derive(status: st, tunnelRunning: running, strings: en)
            return HomeAttention.exitDown(status: st, picker: picker, pings: pings, tunnelRunning: running)
        }
        #expect(down(status(using: using, candidates: online)) == nil)
        #expect(down(status(using: using, candidates: offline)) == "nyc-exit")
        #expect(down(status(using: using, candidates: online), pings: ["10.6.0.2": PingResult(sent: 1, received: 0)])
            == "nyc-exit")
        #expect(down(status(using: using, candidates: offline), running: false) == nil)
        #expect(down(status(candidates: offline)) == nil, "no exit node in use")
    }

    @Test func announcements() {
        #expect(HomeAttention.allowVPN.announces && HomeAttention.exitDown(name: "e").announces)
        #expect(!HomeAttention.noInternet.announces && !HomeAttention.consoleSignIn.announces)
    }
}

@Suite struct PeerFilterTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func countsAndSections() {
        let recent = Int64(now.timeIntervalSince1970) - 20
        let peers = [peer("a", "established", handshake: recent), peer("b", "failed", handshake: recent),
                     peer("c", "trying", handshake: 1), peer("d", "established", handshake: 1)]
        let counts = PeerFilter.counts(peers)
        #expect(counts[.all] == 4 && counts[.direct] == 2 && counts[.relayed] == 2)
        let direct = PeerFilter.direct.sections(peers, now: now)
        #expect(direct.map(\.kind) == [.active, .idle])
        #expect(direct.flatMap(\.peers).map(\.publicKey) == ["a", "d"])
        #expect(PeerFilter.relayed.sections(peers, now: now).flatMap(\.peers).map(\.publicKey) == ["b", "c"])
        #expect(PeerFilter.direct.sections([peer("b", "failed")], now: now).isEmpty)
        #expect(PeerFilter.all.emptyKey == nil && en(PeerFilter.direct.emptyKey!) == "No direct peers right now")
        for filter in PeerFilter.allCases { #expect(en(filter.titleKey) != filter.titleKey) }
    }

    @Test func homeSearchAndRecentPeers() {
        let peers = [peer("a", "established", ip: "10.6.0.5", handshake: 100),
                     peer("bb", "failed", ip: "10.6.0.6", handshake: 300),
                     peer("ccc", "", ip: "10.6.0.7", handshake: 0),
                     peer("dddd", "established", ip: "10.6.0.8", handshake: 200)]
        #expect(HomeSearch.peers(peers, query: "  ").isEmpty, "nothing for an empty query")
        #expect(HomeSearch.peers(peers, query: "10.6.0.6", now: now).map(\.publicKey) == ["bb"])
        #expect(HomeSearch.recentPeers(peers).map(\.publicKey) == ["bb", "dddd", "a"],
                "most recent handshake first, never-handshaked peers left out")
    }
}

/// "Get help" on every error and attention state: the app's title in all
/// five languages, translated.
@Suite struct GetHelpStringsTests {
    @Test func titleInEveryLanguage() {
        let titles = ["en", "fr", "ar", "es", "de"].map { IOSStrings($0, device: "iPhone")("help.get") }
        #expect(titles.allSatisfy { !$0.isEmpty && $0 != "help.get" })
        #expect(titles.first == "Get help")
        #expect(Set(titles).count == 5)
    }

    /// One Arabic word for "relayed" (the peer rows' «ترحيل»).
    @Test func oneArabicTermForRelayed() {
        let ar = IOSStrings("ar", device: "iPhone")
        for key in ["peers.relay", "peers.pathRelay", "home.tile.relayed", "peers.filter.relayed",
                    "peers.filterEmptyRelayed", "peers.relayConnection", "exit.relay"] {
            #expect(ar(key).contains("ترحيل"), "\(key): \(ar(key))")
            #expect(!ar(key).contains("مرحّل"), "\(key): \(ar(key))")
        }
    }
}
