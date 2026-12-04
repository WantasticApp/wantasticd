import Foundation
import Testing
@testable import WantasticConsoleAPI
import WantasticKit

// MARK: - Models in both encodings

/// A ListTenantPeers reply as protojson writes it (int64 strings, RFC 3339,
/// zero values omitted) and as encoding/json writes it (numbers,
/// {seconds,nanos}, zero values present).
private let peersProtojson = #"""
{"peers":[{"id":"p1","account_id":"a1","name":"Office router","public_key":"K1=","assigned_ip":"10.0.0.2",
"allowed_ips":["10.0.0.2/32","192.168.88.0/24"],"created_at":"2026-01-02T03:04:05Z","last_handshake":"2026-12-03T10:00:00.123456789Z",
"is_online":true,"rx_bytes":"123456789012","tx_bytes":"42","tags":["core"],"endpoint":"203.0.113.9:51820",
"endpoint_country_code":"MA","endpoint_country_name":"Morocco","client_type":"wantasticd",
"fingerprint":{"os_family":"routeros","os_version":"7.15","vendor":"MikroTik","confidence":90},
"extended_stats":{"cpu":12.5,"anything":{"nested":[1,2]}}},
{"id":"p2","public_key":"K2=","assigned_ip":"10.0.0.10"}]}
"""#

private let peersEncodingJSON = #"""
{"peers":[{"id":"p1","account_id":"a1","name":"Office router","public_key":"K1=","assigned_ip":"10.0.0.2",
"allowed_ips":null,"created_at":{"seconds":1767323045,"nanos":0},"last_handshake":{"seconds":1796292000,"nanos":123000000},
"is_online":true,"rx_bytes":123456789012,"tx_bytes":42,"tags":null,"endpoint":"","notes":"","notification_enabled":false,
"last_seen_at":null,"fingerprint":null}]}
"""#

@Suite struct ModelDecodingTests {
    @Test func peersDecodeFromProtojson() throws {
        let peers = try PortalDecode.peers(Data(peersProtojson.utf8))
        #expect(peers.count == 2)
        let p = peers[0]
        #expect(p.id == "p1" && p.name == "Office router" && p.assignedIp == "10.0.0.2")
        #expect(p.rxBytes == 123_456_789_012 && p.txBytes == 42)
        #expect(p.isOnline)
        #expect(p.allowedIps.count == 2 && p.tags == ["core"])
        #expect(p.createdAt == Date(timeIntervalSince1970: 1_767_323_045))
        #expect(p.fingerprint?.summary == "MikroTik 7.15")
        #expect(p.endpointCountryName == "Morocco")
        // Zero values omitted: defaults.
        #expect(peers[1].isOnline == false && peers[1].name.isEmpty && peers[1].displayName == "10.0.0.10")
    }

    @Test func peersDecodeFromEncodingJSON() throws {
        let peers = try PortalDecode.peers(Data(peersEncodingJSON.utf8))
        let p = try #require(peers.first)
        #expect(p.rxBytes == 123_456_789_012)
        #expect(p.createdAt == Date(timeIntervalSince1970: 1_767_323_045))
        #expect(abs((p.lastHandshake?.timeIntervalSince1970 ?? 0) - 1_796_292_000.123) < 0.001)
        #expect(p.allowedIps.isEmpty && p.tags.isEmpty && p.fingerprint == nil)
    }

    @Test func dashboardSummaryBothEncodings() throws {
        let protojson = #"""
        {"tenant_id":"t","peers_total":12,"peers_online":9,"bytes_rx":"1099511627776","bytes_tx":"5",
        "uptime":{"window_days":30,"overall_percent":41.5,"bars":[{"slot_start_ms":"1796256000000","score":1,"status":"operational"},
        {"slot_start_ms":"1796169600000","score":-1,"status":"unknown"},{"slot_start_ms":"1796083200000","status":"degraded"}]},
        "activity":[{"id":"x","type":"ssh","title":"SSH to router","state":"ended","timestamp_ms":"1796292000000"}],
        "ssh_sessions_24h":3,"subscription":{"tier":"TIER_PREMIUM","status":"active","current_period_end":"2027-01-01T00:00:00Z"},
        "generated_at_ms":"1796292930000"}
        """#
        let s = try PortalDecode.dashboard(Data(protojson.utf8))
        #expect(s.peersTotal == 12 && s.peersOnline == 9)
        #expect(s.bytesRx == 1_099_511_627_776)
        #expect(s.sshSessions24h == 3)
        #expect(s.subscription?.tier == .premium)
        #expect(s.activity.first?.timestamp == Date(timeIntervalSince1970: 1_796_292_000))
        #expect(s.uptime?.bars.count == 3)

        let encodingJSON = #"""
        {"peers_total":1,"peers_online":0,"bytes_rx":10,"bytes_tx":20,"uptime":null,"activity":null,
        "subscription":{"tier":2,"status":"trialing","current_period_end":{"seconds":1798761600}},"generated_at_ms":1796292930000}
        """#
        let e = try PortalDecode.dashboard(Data(encodingJSON.utf8))
        #expect(e.bytesTx == 20 && e.uptime == nil && e.activity.isEmpty)
        #expect(e.subscription?.tier == .premium)
        #expect(e.subscription?.currentPeriodEnd == Date(timeIntervalSince1970: 1_798_761_600))
    }

    @Test func uptimeSkipsDaysWithoutData() throws {
        let day: TimeInterval = 86_400
        let bars = [
            FleetUptimeBar(slotStart: Date(timeIntervalSince1970: 0), score: -1, status: "unknown"),
            FleetUptimeBar(slotStart: Date(timeIntervalSince1970: day), score: -1, status: "unknown"),
            FleetUptimeBar(slotStart: Date(timeIntervalSince1970: 2 * day), score: 1, status: "operational"),
            FleetUptimeBar(slotStart: Date(timeIntervalSince1970: 3 * day), score: 0.5, status: "degraded"),
            // protojson omits a zero score: all offline that day, which counts.
            FleetUptimeBar(slotStart: Date(timeIntervalSince1970: 4 * day), score: 0, status: "degraded"),
        ]
        let uptime = FleetUptime(windowDays: 30, overallPercent: 15, bars: bars)
        #expect(uptime.daysWithData == 3)
        #expect(abs((uptime.percentSkippingNoData ?? 0) - 50) < 0.0001)
        #expect(FleetUptime(bars: [FleetUptimeBar(slotStart: Date(), score: -1, status: "unknown")]).percentSkippingNoData == nil)
    }

    @Test func accountAndSubscription() throws {
        let account = try PortalDecode.account(Data(#"""
        {"account":{"id":"acc","tier":"TIER_STANDARD"},"full_name":"Ana","email":"owner@example.com","two_fa_method":"totp",
        "peer_count":4,"max_peers":58,"passwordless":true,"own_email":"ana@example.com","last_login":"2026-12-01T08:00:00Z"}
        """#.utf8))
        #expect(account.accountId == "acc" && account.tier == .standard)
        #expect(account.passwordless && account.deletionEmail == "ana@example.com")
        #expect(account.peerCount == 4 && account.maxPeers == 58)

        // The billing fallback when the hub has no subscription.
        let free = try PortalDecode.subscription(Data(#"{"current_tier":"FREE","subscription_status":"none","is_free_tier":true}"#.utf8))
        #expect(free.tier == .free && free.status == "none")
        let paid = try PortalDecode.subscription(Data(#"{"current_tier":"TIER_PREMIUM","subscription_status":"active","current_period_end":"2027-01-01T00:00:00Z","cancel_at_period_end":true}"#.utf8))
        #expect(paid.tier == .premium && paid.cancelAtPeriodEnd)
    }

    @Test func pingSummaryFromTheStream() throws {
        let decode = { (t: String) in try PortalDecode.decode(PingEvent.self, Data(t.utf8)) }
        let events = try [
            decode(#"{"sequence":1,"rtt_ms":10,"success":true}"#),
            decode(#"{"sequence":2,"success":false,"error":"timeout"}"#),
        ]
        let built = PingSummary.from(events)
        #expect(built.sent == 2 && built.received == 1 && built.averageMs == 10 && built.lossPercent == 50)
        let withSummary = events + [try decode(#"{"is_summary":true,"packets_sent":4,"packets_received":4,"avg_rtt_ms":7.5}"#)]
        #expect(PingSummary.from(withSummary) == PingSummary(sent: 4, received: 4, averageMs: 7.5, lossPercent: 0))
    }
}

// MARK: - Sign-in answers

@Suite struct LoginOutcomeTests {
    private func response(_ json: String) throws -> LoginResponse {
        try JSONDecoder.console.decode(LoginResponse.self, from: Data(json.utf8))
    }

    @Test func everyAnswerShapeMapsToItsStep() throws {
        #expect(LoginOutcome.from(try response(#"{"success":true,"session_token":"tok","tenant_id":"acme","email":"a@b.c"}"#))
                == .signedIn(token: "tok", tenantID: "acme", email: "a@b.c"))
        #expect(LoginOutcome.from(try response(#"{"requires_totp":true,"two_fa_method":"totp","message":"Enter the code"}"#))
                == .needsCode(method: "totp", phoneLast4: "", tenantID: ""))
        #expect(LoginOutcome.from(try response(#"{"requires_totp":true,"two_fa_method":"sms","two_fa_phone_last4":"4321"}"#))
                == .needsCode(method: "sms", phoneLast4: "4321", tenantID: ""))
        let captcha = LoginOutcome.from(try response(#"{"captcha_required":true,"session_id":"ls-1","captcha_challenge":{"problem_id":"c1","image_base64":"PHN2Zy8+"},"message":"CAPTCHA_INVALID"}"#))
        #expect(captcha == .needsCaptcha(CaptchaProblem(problemId: "c1", imageBase64: "PHN2Zy8+"), sessionID: "ls-1", message: "CAPTCHA_INVALID"))
        #expect(LoginOutcome.from(try response(#"{"requires_passkey":true,"two_fa_method":"passkey","passkey_options":"{}"}"#)) == .needsPasskey)
        #expect(LoginOutcome.from(try response(#"{"success":false,"message":"INVALID_CREDENTIALS","error_code":"INVALID_CREDENTIALS"}"#))
                == .failed(message: "INVALID_CREDENTIALS", code: "INVALID_CREDENTIALS"))
        // A wrong authenticator code: no requires_totp, a plain failure.
        #expect(LoginOutcome.from(try response(#"{"success":false,"two_fa_method":"totp","message":"Invalid authenticator code"}"#))
                == .failed(message: "Invalid authenticator code", code: ""))
        // success without a token is not a sign-in.
        #expect(LoginOutcome.from(try response(#"{"success":true}"#)) == .failed(message: "", code: ""))
    }

    @Test func requestUsesTheWebConsolesFieldNames() throws {
        let request = LoginRequest(email: "a@b.c", password: "pw", totpCode: "123456", rememberMe: true, fingerprint: "fp",
                                   sessionId: "ls-1", captchaAnswer: "7")
        let object = jsonObject(String(decoding: try JSONEncoder.console.encode(request), as: UTF8.self))
        #expect(object["email"] as? String == "a@b.c")
        #expect(object["totp_code"] as? String == "123456")
        #expect(object["remember_me"] as? Bool == true)
        #expect(object["session_id"] as? String == "ls-1")
        #expect(object["captcha_answer"] as? String == "7")
        #expect(object["fingerprint"] as? String == "fp")
        #expect(object["passkey_assertion"] as? String == "")
    }
}

// MARK: - Events

@Suite struct PeerEventTests {
    @Test func statusChangeFromTheProxy() throws {
        let payload = #"{"type":"status_change","peerId":"p1","isOnline":false,"timestamp":1796292930,"endpoint":"198.51.100.2:4000","rx_bytes":"77"}"#
        let kind = PeerEventKind.parse(ConsoleEvent(type: "peer_event", payload: Data(payload.utf8)))
        guard case .status(let change) = kind else {
            Issue.record("not a status change: \(String(describing: kind))")
            return
        }
        #expect(change.peerID == "p1" && !change.isOnline && change.endpoint == "198.51.100.2:4000" && change.rxBytes == 77)
        let peer = Peer(id: "p1", isOnline: true).applying(change)
        #expect(!peer.isOnline && peer.endpoint == "198.51.100.2:4000" && peer.rxBytes == 77)
    }

    @Test func otherDeviceEventsAskForARefetch() {
        let payload = #"{"type":"peer_removed","peerId":"p9","data":{"peer_id":"p9"}}"#
        #expect(PeerEventKind.parse(ConsoleEvent(type: "peer_event", payload: Data(payload.utf8))) == .changed(type: "peer_removed", peerID: "p9"))
        #expect(PeerEventKind.parse(ConsoleEvent(type: "topology_event", payload: Data("{}".utf8))) == nil)
    }
}

// MARK: - Endpoints, HTTP session, cache

@Suite struct EndpointTests {
    @Test func productionAndOverride() {
        let prod = ConsoleEndpoints.resolve(environment: [:])
        #expect(prod.origin == "https://console.wantastic.app")
        #expect(prod.websocket.absoluteString == "wss://console.wantastic.app/ws")
        #expect(prod.web(.device(id: "p 1", section: "wusp")).absoluteString == "https://console.wantastic.app/devices/p%201/wusp")
        #expect(prod.web(.accountProfile).absoluteString == "https://console.wantastic.app/accounts/profile")
        // The override itself, whatever the build.
        let local = ConsoleEndpoints.override(["WANTASTIC_CONSOLE_URL": "http://localhost:8443/anything"])
        #expect(local?.origin == "http://localhost:8443")
        #expect(local?.websocket.absoluteString == "ws://localhost:8443/ws")
        #expect(ConsoleEndpoints.override(["WANTASTIC_CONSOLE_URL": "ftp://x"]) == nil)
        #expect(ConsoleEndpoints.resolve(environment: ["WANTASTIC_CONSOLE_URL": "ftp://x"]) == .production)
        // Only a Debug build honours it; a Release build is always production.
        let resolved = ConsoleEndpoints.resolve(environment: ["WANTASTIC_CONSOLE_URL": "http://localhost:8443"])
        #if DEBUG
        #expect(resolved == local)
        #else
        #expect(resolved == .production)
        #endif
        let ua = ConsoleEndpoints.userAgent(appVersion: "1.0.0", osVersion: OperatingSystemVersion(majorVersion: 14, minorVersion: 5, patchVersion: 0))
        #expect(ua == "Wantastic/1.0.0 (macOS 14.5; native)")
    }
}

final class FakeHTTP: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    let status: Int
    let headers: [String: String]
    let body: String

    init(status: Int = 200, headers: [String: String] = [:], body: String = "{}") {
        self.status = status
        self.headers = headers
        self.body = body
    }

    var requests: [URLRequest] { lock.withLock { _requests } }

    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _requests.append(request) }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }
}

@Suite struct ConsoleHTTPTests {
    @Test func createSessionReadsTheCookieAndSendsOriginAndRememberMe() async throws {
        let http = FakeHTTP(headers: ["Set-Cookie": "tenant_session=abc123; Path=/; HttpOnly; Secure; SameSite=Lax"],
                            body: #"{"expires_at":"2027-01-02T00:00:00Z","remember_me":true}"#)
        let client = ConsoleHTTP(endpoints: .production, http: http, userAgent: "UA")
        let session = try await client.createSession(grpcSessionToken: "grpc", tenantID: "acme", email: "a@b.c", rememberMe: true)
        #expect(session.token == "abc123")
        #expect(session.expiresAt == FlexDate.parse("2027-01-02T00:00:00Z"))
        let request = try #require(http.requests.first)
        #expect(request.url?.absoluteString == "https://console.wantastic.app/api/session")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Origin") == "https://console.wantastic.app")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = jsonObject(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        #expect(body["grpc_session_token"] as? String == "grpc")
        #expect(body["remember_me"] as? Bool == true)
    }

    @Test func refusedOrCookielessSessionsThrow() async {
        let refused = ConsoleHTTP(endpoints: .production, http: FakeHTTP(status: 401), userAgent: "UA")
        await #expect(throws: ConsoleHTTPError.status(401)) {
            _ = try await refused.createSession(grpcSessionToken: "g", tenantID: "t", email: "e")
        }
        let noCookie = ConsoleHTTP(endpoints: .production, http: FakeHTTP(), userAgent: "UA")
        await #expect(throws: ConsoleHTTPError.noSessionCookie) {
            _ = try await noCookie.createSession(grpcSessionToken: "g", tenantID: "t", email: "e")
        }
    }

    @Test func appHandoffExchangeReturnsTheConsoleSession() async throws {
        let http = FakeHTTP(headers: ["Set-Cookie": "tenant_session=hand123; Path=/; HttpOnly; Secure; SameSite=Lax"],
                            body: #"{"tenant_id":"acme","email":"a@b.c","expires_at":"2027-01-02T00:00:00Z"}"#)
        let client = ConsoleHTTP(endpoints: .production, http: http, userAgent: "UA")
        let session = try await client.exchangeAppHandoff(code: "one-time", verifier: "v", devicePublicKey: "k", client: "app-ios")
        #expect(session.token == "hand123" && session.tenantID == "acme" && session.email == "a@b.c")
        let request = try #require(http.requests.first)
        #expect(request.url?.absoluteString == "https://console.wantastic.app/api/app-handoff/exchange")
        let body = jsonObject(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        #expect(body["code"] as? String == "one-time" && body["code_verifier"] as? String == "v")
        #expect(body["device_public_key"] as? String == "k" && body["client"] as? String == "app-ios")
    }

    @Test func aPortalWithoutTheHandoffRefusesIt() async {
        let client = ConsoleHTTP(endpoints: .production, http: FakeHTTP(status: 404), userAgent: "UA")
        await #expect(throws: ConsoleHTTPError.status(404)) {
            _ = try await client.exchangeAppHandoff(code: "c", verifier: "v", devicePublicKey: "k")
        }
    }

    @Test func logoutSignsOutThisAccountOnly() async throws {
        let http = FakeHTTP()
        await ConsoleHTTP(endpoints: .production, http: http, userAgent: "UA").logout(token: "abc123")
        let request = try #require(http.requests.first)
        #expect(request.url?.path == "/api/logout")
        #expect(request.value(forHTTPHeaderField: "Cookie") == "tenant_session=abc123")
        #expect(String(decoding: request.httpBody ?? Data(), as: UTF8.self) == #"{"all":false}"#)
    }
}

@Suite struct ResponseCacheTests {
    @Test func perAccountFilesClearedOnSignOut() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("console-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ResponseCache(root: root)
        cache.write(Data("one".utf8), tenant: "acme", key: "ListTenantPeers")
        cache.write(Data("two".utf8), tenant: "other", key: "ListTenantPeers")
        #expect(cache.read(tenant: "acme", key: "ListTenantPeers")?.data == Data("one".utf8))
        // File names never carry the account or key in clear.
        let names = try FileManager.default.subpathsOfDirectory(atPath: root.path).joined(separator: " ")
        #expect(!names.contains("acme") && !names.contains("ListTenantPeers"))
        cache.clear(tenant: "acme")
        #expect(cache.read(tenant: "acme", key: "ListTenantPeers") == nil)
        #expect(cache.read(tenant: "other", key: "ListTenantPeers") != nil)
        cache.clearAll()
        #expect(cache.read(tenant: "other", key: "ListTenantPeers") == nil)
        #expect(ResponseCache(root: nil).read(tenant: "acme", key: "x") == nil)
    }
}

// MARK: - Connection

@Suite struct ConsoleConnectionTests {
    @Test func backoffStepsWithJitter() {
        #expect(ConsoleConnection.backoff(attempt: 0, jitter: 0) == .seconds(1))
        #expect(ConsoleConnection.backoff(attempt: 2, jitter: 0) == .seconds(5))
        #expect(ConsoleConnection.backoff(attempt: 9, jitter: 0) == .seconds(30))
        #expect(ConsoleConnection.backoff(attempt: 1, jitter: 0.2) == .milliseconds(2400))
    }

    @Test func reconnectsWithANewKeyExchangeAndReplaysSubscriptions() async throws {
        let first = ScriptedConsole(tenantID: "acme")
        let second = ScriptedConsole(tenantID: "acme") { _, _ in ["peers": []] }
        let queue = ConsoleQueue([first, second])
        let connection = ConsoleConnection(makeTransport: { queue.next(token: $0) }, sleep: { _ in })
        #expect(try await connection.open(token: "tok") == "acme")
        await connection.subscribe(peerID: "p1")
        try await waitFor { first.controls == ["subscribe_peer:p1"] }

        await first.drop()
        try await waitFor { queue.usedTokens.count == 2 }
        // The next call waits for the reconnect and runs on the new socket.
        let client = try await connection.currentClient(timeout: .seconds(5))
        _ = try await client.call("TenantPeerService", "ListTenantPeers", json: Data("{}".utf8))
        #expect(second.methods == ["ListTenantPeers"])
        try await waitFor { second.controls == ["subscribe_peer:p1"] }
        #expect(queue.usedTokens == ["tok", "tok"])
        await connection.close()
    }

    @Test func aCookieThatNoLongerSignsInEndsTheSession() async throws {
        let first = ScriptedConsole(tenantID: "acme")
        let anonymous = ScriptedConsole(tenantID: nil)
        let queue = ConsoleQueue([first, anonymous])
        let connection = ConsoleConnection(makeTransport: { queue.next(token: $0) }, sleep: { _ in })
        try await connection.open(token: "tok")
        await first.drop()
        try await waitFor { await connection.state == .sessionEnded }
        await #expect(throws: ConsoleError.notReady) { _ = try await connection.currentClient(timeout: .milliseconds(100)) }
    }

    @Test func eventsFromEveryConnectionArriveOnOneStream() async throws {
        let first = ScriptedConsole(tenantID: "acme")
        let queue = ConsoleQueue([first])
        let connection = ConsoleConnection(makeTransport: { queue.next(token: $0) }, sleep: { _ in })
        try await connection.open(token: "tok")
        await first.pushPlainEvent(["type": "peer_event", "payload": ["type": "status_change", "peerId": "p1", "isOnline": true]])
        var iterator = connection.events.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event?.type == "peer_event")
        await connection.close()
    }

    @Test func liveAPIReadsCacheAndRetriesOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("console-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let console = ScriptedConsole(tenantID: "acme") { method, request in
            switch method {
            case "ListTenantPeers": return ["peers": [["id": "p1", "public_key": "K", "is_online": true]]]
            case "DeleteTenantAccount":
                return request["confirm_email"] as? String == "a@b.c" && request["password"] as? String == "pw"
                    ? ["success": true] : ["success": false, "message": "Incorrect password"]
            default: return [:]
            }
        }
        let queue = ConsoleQueue([console])
        let connection = ConsoleConnection(makeTransport: { queue.next(token: $0) }, sleep: { _ in })
        try await connection.open(token: "tok")
        let api = LivePortalAPI(connection: connection, cache: ResponseCache(root: root))
        let peers = try await api.peers()
        #expect(peers.map(\.id) == ["p1"])
        let cached = await api.lastGood(.peers, PortalDecode.peers)
        #expect(cached?.value.map(\.id) == ["p1"])
        try await api.deleteAccount(confirmEmail: "a@b.c", password: "pw")
        // The hub's refusal (account_erasure.go): success false and its text.
        await #expect(throws: ConsoleError.refused(ConsoleSessionText.incorrectPassword)) {
            try await api.deleteAccount(confirmEmail: "a@b.c", password: "wrong")
        }
        #expect(ConsoleError.refused("Incorrect password").isCredentialsError)
        #expect(ConsoleError.refused("The email does not match this account").isCredentialsError)
        #expect(!ConsoleError.refused(ConsoleSessionText.unexpected).isCredentialsError)
        await connection.close()
    }

    /// Plan §4.4: opened offline with a stored session, the screens find
    /// that account's cache at once, and a read gives up quickly.
    @Test func offlineAtOpenStillFindsTheStoredAccountsCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("console-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ResponseCache(root: root)
        cache.write(Data(#"{"peers":[{"id":"z","name":"Cached"}]}"#.utf8), tenant: "acme", key: ReadKey.peers.cacheKey)
        let connection = ConsoleConnection(connectTimeout: .milliseconds(50), makeTransport: { _ in FailingTransport() },
                                           sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let api = LivePortalAPI(connection: connection, cache: cache, offlineWait: .milliseconds(100))
        await #expect(throws: (any Error).self) { try await connection.open(token: "tok", knownTenant: "acme") }
        #expect(await connection.tenantID == "acme")
        guard case .reconnecting = await connection.state else {
            Issue.record("not reconnecting after a failed open")
            return
        }
        let started = ContinuousClock.now
        await #expect(throws: ConsoleError.connectionLost) { _ = try await api.peers() }
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(await api.lastGood(.peers, PortalDecode.peers)?.value.map(\.id) == ["z"])
        // Without a token nothing is assumed about the account.
        await #expect(throws: (any Error).self) { try await connection.open(token: nil, knownTenant: "acme") }
        #expect(await api.cachedReply(.peers) == nil)
        await connection.close()
    }

    @Test func shutdownEndsTheEventAndStateStreams() async {
        let connection = ConsoleConnection(makeTransport: { _ in FailingTransport() }, sleep: { _ in })
        await connection.shutdown()
        var events = 0
        for await _ in connection.events { events += 1 }
        var states: [ConnectionState] = []
        for await state in connection.states { states.append(state) }
        #expect(events == 0)
        #expect(states.last == .closed)
    }
}

/// A socket that never comes up (offline).
struct FailingTransport: ConsoleTransport {
    func send(_ text: String) async throws { throw ConsoleError.connectionLost }
    func receive() async throws -> String { throw ConsoleError.connectionLost }
    func close() async {}
}

/// Polls until condition holds (up to 5 s).
func waitFor(_ condition: @Sendable () async -> Bool) async throws {
    for _ in 0..<500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("condition not met in time")
}
