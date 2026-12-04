import Foundation
import Testing
@testable import WantasticAppModel
import WantasticControl
import WantasticTray

private let s = IOSStrings("en", device: "iPhone")
private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func status(running: Bool = true, device: Bool = true, claim: ClaimStatus? = nil, hub: Bool? = true,
                    exit: ExitNodeStatus? = nil, local: Bool = false, peers: [PeerInfo] = []) -> StatusResponse {
    var st = StatusResponse()
    st.running = running
    st.deviceRunning = device
    st.claim = claim
    st.hubReachable = hub
    st.hubLastHandshake = 1
    st.ips = ["10.6.0.7/32"]
    st.rxBytes = 2048
    st.txBytes = 1024
    st.exitNodeState = exit
    st.localAccess = local
    st.peers = peers
    return st
}

private func exitState(using: ExitUse? = nil, candidates: [ExitCandidate] = [], offering: Bool = false,
                       clientSupported: Bool = true) -> ExitNodeStatus {
    var es = ExitNodeStatus()
    es.supported = true
    es.clientSupported = clientSupported
    es.offering = offering
    es.using = using
    es.candidates = candidates
    return es
}

@Suite struct OnboardingTests {
    @Test func theDeclarationAlwaysComesFirst() {
        for signedIn in [false, true] {
            for vpn in [false, true] {
                #expect(OnboardingStep.next(declarationAccepted: false, signedIn: signedIn, hasVPNConfiguration: vpn,
                                            permissionDenied: false) == .declaration)
            }
        }
    }

    @Test func thenSignInThenVPNThenReady() {
        #expect(OnboardingStep.next(declarationAccepted: true, signedIn: false, hasVPNConfiguration: true,
                                    permissionDenied: false) == .signIn)
        #expect(OnboardingStep.next(declarationAccepted: true, signedIn: true, hasVPNConfiguration: false,
                                    permissionDenied: true) == .vpnPermission(denied: true))
        #expect(OnboardingStep.next(declarationAccepted: true, signedIn: true, hasVPNConfiguration: true,
                                    permissionDenied: false) == .ready)
    }
}

@Suite struct HomeHeroTests {
    @Test func everyTrayStateMapsToAHero() {
        let cases: [(StatusResponse?, TunnelStatus, TrayState, HomeHero.Action, String)] = [
            (status(), .connected, .connected, .disconnect, "checkmark.circle.fill"),
            (status(exit: exitState(using: ExitUse(ip: "10.6.0.9", hostname: "gw", state: "active"))), .connected,
             .exitActive, .disconnect, "arrow.up.right.circle.fill"),
            (status(hub: false), .connected, .noInternet, .disconnect, "exclamationmark.triangle.fill"),
            (status(running: true, device: false), .disconnected, .disconnected, .connect, "power"),
            (nil, .disconnected, .daemonDown, .connect, "power"),
            (status(claim: ClaimStatus(url: "https://console.wantastic.app/#desktop?k=1", publicKey: "k")),
             .disconnected, .notSignedIn, .signIn, "person.crop.circle.badge.questionmark"),
        ]
        for (st, tunnel, state, action, symbol) in cases {
            let home = HomeViewState.derive(status: st, latency: GatewayLatency(), tunnelStatus: tunnel, strings: s)
            #expect(home.hero.state == state)
            #expect(home.hero.action == action, "\(state)")
            #expect(home.hero.symbol == symbol, "\(state)")
            #expect(!home.hero.status.hasPrefix("●") && !home.hero.status.hasPrefix("○"), "\(state)")
        }
    }

    @Test func statusLinesAreTheTrays() {
        let connected = HomeViewState.derive(status: status(), latency: GatewayLatency(), tunnelStatus: .connected, strings: s)
        #expect(connected.hero.status == "Connected")
        let exit = HomeViewState.derive(status: status(exit: exitState(using: ExitUse(ip: "10.6.0.9", hostname: "gw",
                                                                                     state: "active"))),
                                        latency: GatewayLatency(), tunnelStatus: .connected, strings: s)
        #expect(exit.hero.status == "Connected through gw")
        let down = HomeViewState.derive(status: nil, latency: GatewayLatency(), tunnelStatus: .disconnected, strings: s)
        #expect(down.hero.status == "Disconnected")
    }

    @Test func aRunningActionShowsProgressAndLocksTheControl() {
        let home = HomeViewState.derive(status: status(running: true, device: false), latency: GatewayLatency(),
                                        tunnelStatus: .disconnected, action: .connecting, strings: s)
        #expect(home.hero.busy && !home.hero.enabled && home.hero.isOn)
        #expect(home.hero.status == "Connecting…")
        #expect(home.hero.tone == .progress)
    }

    @Test func thisDeviceRows() {
        let lat = GatewayLatency(measured: true, replied: true, ms: 12.4)
        let home = HomeViewState.derive(status: status(), latency: lat, tunnelStatus: .connected, strings: s)
        #expect(home.vpnIP == "10.6.0.7")
        #expect(home.latency == "12 ms")
        #expect(home.traffic == "↓ \(s.bytes(2048))  ↑ \(s.bytes(1024))" && home.traffic.hasPrefix("↓ 2"))
        let missed = HomeViewState.derive(status: status(), latency: GatewayLatency(measured: true, misses: 1),
                                          tunnelStatus: .connected, strings: s)
        #expect(missed.latency == "No reply")
        let down = HomeViewState.derive(status: status(running: true, device: false), latency: lat,
                                        tunnelStatus: .disconnected, strings: s)
        #expect(down.vpnIP == "—" && down.latency == "—")
    }

    @Test func exitOfferIsKeptOnIOSWithItsCost() {
        // I-D1: the owner keeps "Allow this device as exit node" on iOS.
        let on = HomeViewState.derive(status: status(exit: exitState(offering: true)), latency: GatewayLatency(),
                                      tunnelStatus: .connected, strings: s)
        #expect(on.offer.title == "Allow this iPhone as exit node")
        #expect(on.offer.isOn && on.offer.enabled)
        #expect(on.offer.footer.contains("battery") && on.offer.footer.contains("memory"))
        let down = HomeViewState.derive(status: status(exit: exitState(offering: true)), latency: GatewayLatency(),
                                        tunnelStatus: .disconnected, strings: s)
        #expect(!down.offer.enabled && down.offer.footer == "Connect to change this.")
        let pending = HomeViewState.derive(status: status(exit: exitState()), latency: GatewayLatency(),
                                           tunnelStatus: .connected, offerPending: true, strings: s)
        #expect(pending.offer.pending && !pending.offer.enabled)
    }

    /// The core's reason is English and technical; the footer says it in the
    /// app's language.
    @Test func unsupportedOfferIsLocalized() {
        var es = exitState()
        es.supported = false
        es.unsupportedReason = "exit-node NAT is unsupported (ios)"
        let home = HomeViewState.derive(status: status(exit: es), latency: GatewayLatency(), tunnelStatus: .connected,
                                        strings: IOSStrings("fr", device: "iPhone"))
        #expect(!home.offer.enabled)
        #expect(home.offer.footer == "Les nœuds de sortie ne sont pas disponibles sur cet iPhone pour le moment.")
        #expect(!home.offer.footer.contains("ios)"))
    }

    @Test func localAccessUsesPhoneWording() {
        let home = HomeViewState.derive(status: status(local: true), latency: GatewayLatency(), tunnelStatus: .connected,
                                        strings: IOSStrings("en", device: "iPad"))
        #expect(home.localAccess.title == "Share this iPad's local network")
        #expect(home.localAccess.isOn && home.localAccess.enabled)
        #expect(home.localAccess.footer == "Lets your other devices reach the Wi-Fi network this iPad is on.")
    }

    @Test func missingConfigurationShowsTheAllowBanner() {
        let home = HomeViewState.derive(status: nil, latency: GatewayLatency(), tunnelStatus: .invalid,
                                        hasVPNConfiguration: false, strings: s)
        #expect(home.showsAllowBanner)
    }

    @Test func gatewayMissesBuildAStreakAndAReplyEndsIt() {
        let miss = PingResponse(results: [PingResult(sent: 1, received: 0)])
        let hit = PingResponse(results: [PingResult(sent: 1, received: 1, avgMs: 9)])
        var l = GatewayProbe.update(GatewayLatency(), lastAt: nil, reply: miss, now: now)
        #expect(l.misses == 1 && l.measured && !l.replied)
        l = GatewayProbe.update(l, lastAt: now, reply: miss, now: now.addingTimeInterval(5))
        #expect(l.misses == 2)
        l = GatewayProbe.update(l, lastAt: now, reply: hit, now: now.addingTimeInterval(10))
        #expect(l.misses == 0 && l.replied && l.ms == 9)
        let busy = PingResponse(error: "busy")
        #expect(GatewayProbe.update(l, lastAt: now, reply: busy) == l)
    }
}

@Suite struct ExitPickerTests {
    private let candidates = [
        ExitCandidate(ip: "10.6.0.2", hostname: "home-gw", path: "direct", offers: "yes", online: true),
        ExitCandidate(ip: "10.6.0.3", hostname: "office", path: "relay", offers: "yes", online: true),
        ExitCandidate(ip: "10.6.0.4", hostname: "laptop", path: "direct", offers: "yes", online: false),
        ExitCandidate(ip: "10.6.0.5", hostname: "nas", path: "direct", offers: "no", online: true),
    ]

    @Test func noneFirstThenCandidates() {
        let p = ExitPickerState.derive(status: status(exit: exitState(candidates: candidates)), tunnelRunning: true, strings: s)
        #expect(p.noneChecked && p.noneEnabled && p.message == nil)
        #expect(p.rows.map(\.ip) == ["10.6.0.2", "10.6.0.3", "10.6.0.4", "10.6.0.5"])
        #expect(p.rows.map(\.enabled) == [true, true, false, false])
        #expect(p.rows.map(\.detail) == ["Direct", "Relay", "Offline", "Not an exit node"])
    }

    @Test func pendingThenActive() {
        let st = status(exit: exitState(using: ExitUse(ip: "10.6.0.2", hostname: "home-gw", state: "pending"),
                                        candidates: candidates))
        let pending = ExitPickerState.derive(status: st, pendingIP: "10.6.0.2", tunnelRunning: true, strings: s)
        #expect(pending.rows[0].pending && !pending.noneEnabled && !pending.rows[1].enabled)
        let active = status(exit: exitState(using: ExitUse(ip: "10.6.0.2", hostname: "home-gw", state: "active"),
                                            candidates: candidates))
        let done = ExitPickerState.derive(status: active, tunnelRunning: true, strings: s)
        #expect(done.rows[0].checked && !done.noneChecked && !done.rows[0].pending)
    }

    @Test func latencyIsShownBesideThePath() {
        let p = ExitPickerState.derive(status: status(exit: exitState(candidates: candidates)),
                                       latency: ["10.6.0.2": PingResult(sent: 1, received: 1, avgMs: 21)],
                                       tunnelRunning: true, strings: s)
        #expect(p.rows[0].detail == "Direct · 21 ms")
    }

    @Test func messagesForEmptyUnsupportedAndDisconnected() {
        #expect(ExitPickerState.derive(status: status(exit: exitState()), tunnelRunning: true, strings: s).message
            == "No device in this network offers to be an exit node yet.")
        #expect(ExitPickerState.derive(status: status(exit: exitState(clientSupported: false)), tunnelRunning: true,
                                       strings: s).message == "Exit nodes are not available on this iPhone right now.")
        #expect(ExitPickerState.derive(status: status(exit: exitState(candidates: candidates)), tunnelRunning: false,
                                       strings: s).message == "Connect to change this.")
    }
}

@Suite struct PeerTests {
    @Test func badgeTable() {
        #expect(PeerBadge.of(PeerInfo(isP2P: true, p2pState: "established")) == .direct)
        #expect(PeerBadge.of(PeerInfo(isP2P: true, p2pState: "trying")) == .connecting)
        #expect(PeerBadge.of(PeerInfo(isP2P: true, p2pState: "failed"), lastPing: PingResult(path: "tcp")) == .relayTCP)
        #expect(PeerBadge.of(PeerInfo(isP2P: true, p2pState: "failed")) == .relay)
        #expect(PeerBadge.of(PeerInfo(isP2P: true, p2pState: "")) == .relay)
        for badge in PeerBadge.allCases {
            #expect(s(badge.titleKey) != badge.titleKey)
            #expect(s(badge.explanationKey) != badge.explanationKey)
        }
    }

    @Test func sectionsAreKeyedByPublicKeyEvenWhenNamesAndIPsCollide() {
        let recent = Int64(now.timeIntervalSince1970) - 30
        let old = Int64(now.timeIntervalSince1970) - 3600
        let peers = [
            PeerInfo(publicKey: "B", assignedIP: "10.6.0.2", hostname: "router", isP2P: true, lastHandshake: recent),
            PeerInfo(publicKey: "A", assignedIP: "10.6.0.2", hostname: "router", isP2P: true, lastHandshake: recent),
            PeerInfo(publicKey: "C", assignedIP: "10.6.0.9", hostname: "Zed", isP2P: true, lastHandshake: old),
            PeerInfo(publicKey: "H", assignedIP: "10.6.0.1", hostname: "hub", isP2P: false, lastHandshake: recent),
            PeerInfo(publicKey: "A", assignedIP: "10.6.0.2", hostname: "router", isP2P: true, lastHandshake: recent),
        ]
        let sections = PeerList.sections(peers, now: now)
        #expect(sections.map(\.kind) == [.active, .idle])
        #expect(sections[0].peers.map(\.publicKey) == ["A", "B"], "same name: stable order by key, duplicates dropped")
        #expect(sections[1].peers.map(\.publicKey) == ["C"])
        #expect(PeerList.sections(peers, query: "zed", now: now).flatMap(\.peers).map(\.publicKey) == ["C"])
        #expect(PeerList.sections(peers, query: "10.6.0.2", now: now).flatMap(\.peers).count == 2)
        #expect(PeerList.sections(peers, query: "nothing", now: now).isEmpty)
    }

    @Test func pingTexts() {
        let r = PingResult(path: "direct", sent: 4, received: 4, lossPct: 0, minMs: 10, avgMs: 12, maxMs: 15, jitterMs: 1.2)
        #expect(PeerList.pingText(r, s) == "12 ms")
        #expect(PeerList.pingText(PingResult(sent: 3, received: 0), s) == "No reply")
        #expect(PeerList.pingText(nil, s) == nil)
        #expect(PeerList.pingDetail(r, s) == "min 10 ms · avg 12 ms · max 15 ms · loss 0% · jitter 1 ms")
        #expect(PeerList.pingPath(r, s) == "The ping went direct.")
        #expect(PeerList.pingPath(PingResult(path: "tcp"), s) == "The ping went through the relay over TCP.")
    }
}

@Suite struct DiagnosticsTests {
    @Test func privateKeysNeverLeave() {
        let key = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="
        let core = """
        {"private_key": "\(key)", "public_key": "abc", "PrivateKey":"\(key)"}
        loaded private key \(key) from disk
        """
        let report = DiagnosticsReport(appVersion: "1.0.0", build: "1", osVersion: "27.2", model: "iPhone17,1",
                                       vpnStatus: "connected", memory: (26_000_000, 20_000_000), core: core,
                                       coreSource: "core diagnostics")
        let text = report.text
        #expect(!text.contains(key))
        #expect(text.contains(#""private_key": "[redacted]""#))
        #expect(text.contains(#""public_key": "abc""#))
        #expect(text.contains("Extension memory: phys_footprint 26000000 B"))
        #expect(text.hasPrefix("Wantastic for iOS 1.0.0 (1)"))
    }

    @Test func logTailKeepsTheLastLines() {
        let log = (1...600).map { "line \($0)" }.joined(separator: "\n")
        let tail = DiagnosticsReport.tail(log)
        #expect(tail.split(separator: "\n").count == 500)
        #expect(tail.hasSuffix("line 600") && tail.hasPrefix("line 101"))
    }
}

@Suite struct HandoffTests {
    private let handoff = ConsoleHandoff(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", state: "st4te")

    @Test func challengeIsRFC7636S256() {
        // RFC 7636 appendix B.
        #expect(handoff.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func claimURLCarriesTheMarkerAndTheHandoffRequest() throws {
        let link = "https://console.wantastic.app/#desktop?claim_public_key=ab%2Bc&wantastic_server=https%3A%2F%2Fconsole.wantastic.app&hostname=iPhone"
        let url = try #require(handoff.claimURL(link, client: "app-ios"))
        let text = url.absoluteString
        #expect(text.hasPrefix("https://console.wantastic.app/?client=app-ios#desktop?claim_public_key=ab%2Bc&"))
        #expect(text.contains("&return_to=wantastic%3A%2F%2Fclaimed&app_state=st4te&app_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&app_challenge_method=S256"))
        #expect(!text.contains(handoff.verifier), "the verifier never leaves the app")
    }

    @Test func onlyOurCallbackWithItsStateIsExchanged() {
        #expect(handoff.callback(URL(string: "wantastic://claimed?code=abc&state=st4te")) == .code("abc"))
        #expect(handoff.callback(URL(string: "wantastic://claimed?code=abc&state=other")) == .fallback)
        #expect(handoff.callback(URL(string: "wantastic://claimed?state=st4te")) == .fallback)
        #expect(handoff.callback(URL(string: "https://console.wantastic.app/claimed?code=abc&state=st4te")) == .fallback)
        #expect(handoff.callback(nil) == .fallback, "no callback (portal without the hand-off): own sign-in")
    }

    @Test func freshHandoffsDiffer() {
        let a = ConsoleHandoff.make(), b = ConsoleHandoff.make()
        #expect(a.verifier != b.verifier && a.state != b.state)
        #expect(a.verifier.count >= 43 && !a.verifier.contains("=") && !a.verifier.contains("+"))
    }
}

@Suite struct HandoffFlowTests {
    private func callback(_ h: ConsoleHandoff, code: String = "c0de") -> URL? {
        URL(string: "wantastic://claimed?code=\(code)&state=\(h.state)")
    }

    /// The usual order: claim.wait returns on the approval, the portal's
    /// redirect with the code comes after. The sheet must stay open for it.
    @Test func claimWaitFirstThenCallbackKeepsTheCode() {
        var flow = HandoffFlow(expectsCallback: true)
        let h = flow.begin(sheet: true)
        #expect(flow.claimed() == .afterGrace, "the claim must not close the sheet at once")
        #expect(flow.received(callback(h), fromSheet: true) == .exchange(code: "c0de", handoff: h))
        #expect(flow.pending == nil && !flow.sheetOpen)
        #expect(flow.claimed() == .none)
        #expect(HandoffFlow.grace == .seconds(5))
    }

    @Test func callbackFirstThenClaim() {
        var flow = HandoffFlow(expectsCallback: true)
        let h = flow.begin(sheet: true)
        #expect(flow.received(callback(h), fromSheet: true) == .exchange(code: "c0de", handoff: h))
        #expect(flow.claimed() == .none, "the sheet already closed itself")
    }

    @Test func codesAreSingleUseAndStateBound() {
        var flow = HandoffFlow()
        let h = flow.begin(sheet: true)
        #expect(flow.received(URL(string: "wantastic://claimed?code=x&state=other"), fromSheet: false) == .fallback)
        #expect(flow.pending == h, "a foreign callback does not consume the hand-off")
        #expect(flow.received(callback(h), fromSheet: false) == .exchange(code: "c0de", handoff: h))
        #expect(flow.received(callback(h), fromSheet: false) == .fallback)
    }

    /// "Open in Safari", then "Open again": the Safari return still matches.
    @Test func attemptsShareOneHandoff() {
        var flow = HandoffFlow()
        let safari = flow.begin(sheet: false)
        #expect(flow.claimed() == .none, "no sheet to close")
        let sheet = flow.begin(sheet: true)
        #expect(sheet == safari)
        #expect(flow.received(nil, fromSheet: true) == .fallback, "user closed the sheet")
        #expect(flow.pending == safari, "closing the sheet keeps the hand-off for the Safari return")
        #expect(flow.received(callback(safari), fromSheet: false) == .exchange(code: "c0de", handoff: safari))
    }

    @Test func sheetThatNeverStartedIsNotWaitedFor() {
        var flow = HandoffFlow(expectsCallback: true)
        _ = flow.begin(sheet: true)
        flow.sheetClosed()
        #expect(flow.claimed() == .none)
    }

    /// Until the portal redirects, no callback can come: close at once.
    @Test func portalWithoutTheHandoffClosesAtOnce() {
        #expect(!HandoffFlow.portalRedirects)
        var flow = HandoffFlow()
        _ = flow.begin(sheet: true)
        #expect(flow.claimed() == .now)
    }
}

@Suite struct PlainTextTests {
    /// Copy in Arabic must not carry the display's bidi isolates.
    @Test func copiedValuesCarryNoBidiControls() {
        let ar = IOSStrings("ar", device: "iPhone")
        for value in ["10.255.255.7", "203.0.113.4:51820", "fd00::1", "[2001:db8::1]:51820"] {
            let shown = ar.ltr(value)
            #expect(shown != value, "Arabic display wraps the value")
            #expect(IOSStrings.plain(shown) == value)
        }
        let marks = "\u{200E}\u{200F}\u{061C}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"
        #expect(IOSStrings.plain(marks + "a.b" + marks) == "a.b")
        #expect(IOSStrings.plain("سلام 1.2.3.4") == "سلام 1.2.3.4", "letters stay")
    }
}

@Suite struct IOSStringsTests {
    @Test func everyKeyInEveryLanguageWithTheSamePlaceholders() throws {
        let en = try #require(iosCatalog["en"])
        #expect(Set(iosCatalog.keys) == ["en", "fr", "ar", "es", "de"])
        for lang in ["fr", "ar", "es", "de"] {
            let other = try #require(iosCatalog[lang])
            #expect(Set(other.keys) == Set(en.keys),
                    "\(lang): missing \(Set(en.keys).subtracting(other.keys).sorted()), extra \(Set(other.keys).subtracting(en.keys).sorted())")
            for (key, text) in en {
                let translated = other[key] ?? ""
                #expect(!translated.isEmpty, "\(lang) \(key)")
                #expect(placeholders(translated) == placeholders(text), "\(lang) \(key)")
            }
        }
    }

    @Test func deviceIsFilledAndTrayKeysFallBack() {
        #expect(IOSStrings("fr", device: "iPad")("home.thisDevice") == "Cet iPad")
        #expect(IOSStrings("de", device: "iPhone")("home.local") == "Lokales Netzwerk dieses iPhones teilen")
        #expect(s("consent.title") == "Your data and Wantastic", "the tray's key, same words as the Mac")
        #expect(IOSStrings("pt").language == "en")
        #expect(s("no.such.key") == "no.such.key")
    }

    private func placeholders(_ text: String) -> Set<String> {
        Set(text.matches(of: /\{([a-z0-9]+)\}/).map { String($0.output.1) })
    }
}
