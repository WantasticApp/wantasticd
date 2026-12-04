import Foundation
import Testing
@testable import WantasticConsole
@testable import WantasticConsoleAPI
import WantasticKit

/// A PortalAPI that answers from fixtures and records writes.
final class FakePortalAPI: PortalAPI, @unchecked Sendable {
    private let lock = NSLock()
    var peerList: [Peer] = []
    var summary = DashboardSummary()
    var accountInfo = AccountInfo()
    var subscriptionStatus = SubscriptionStatus()
    var loginAnswers: [LoginResponse] = []
    var failReads: ConsoleError?
    var deleteError: ConsoleError?
    var cached: [ReadKey: Data] = [:]
    private(set) var calls: [String] = []
    private(set) var loginRequests: [LoginRequest] = []

    private func record(_ call: String) { lock.withLock { calls.append(call) } }
    var callLog: [String] { lock.withLock { calls } }

    func login(_ request: LoginRequest) async throws -> LoginResponse {
        lock.withLock {
            loginRequests.append(request)
            calls.append("login")
            return loginAnswers.isEmpty ? LoginResponse(success: true, sessionToken: "hub", tenantId: "acme") : loginAnswers.removeFirst()
        }
    }
    func send2FACode(tenantID: String, channel: String) async throws -> Send2FACodeReply {
        record("send2FACode:\(channel)")
        return try JSONDecoder.console.decode(Send2FACodeReply.self, from: Data(#"{"success":true}"#.utf8))
    }
    func requestPasswordReset(email: String, captchaID: String, captchaAnswer: String) async throws -> PasswordResetStart {
        record("requestPasswordReset")
        return PasswordResetStart(success: true, resetToken: "r1", phoneMasked: "***-1234")
    }
    func verifyResetCode(resetToken: String, code: String) async throws -> PasswordResetStep {
        record("verifyResetCode")
        return PasswordResetStep(success: true, verifiedToken: "v1")
    }
    func resetPassword(verifiedToken: String, newPassword: String) async throws -> PasswordResetStep {
        record("resetPassword")
        return PasswordResetStep(success: true)
    }
    func dashboardSummary() async throws -> DashboardSummary {
        record("dashboard")
        if let failReads { throw failReads }
        return summary
    }
    func peers() async throws -> [Peer] {
        record("peers")
        if let failReads { throw failReads }
        return peerList
    }
    func peer(id: String) async throws -> Peer {
        record("peer:\(id)")
        if let failReads { throw failReads }
        guard let p = peerList.first(where: { $0.id == id }) else { throw ConsoleError.refused("not found") }
        return p
    }
    func peerStats(id: String) async throws -> PeerStats {
        record("stats:\(id)")
        return PeerStats(peerId: id, rxBytes: 1, txBytes: 2, isOnline: true)
    }
    func account() async throws -> AccountInfo {
        record("account")
        return accountInfo
    }
    func subscription() async throws -> SubscriptionStatus {
        record("subscription")
        return subscriptionStatus
    }
    func cachedReply(_ key: ReadKey) async -> (data: Data, savedAt: Date)? {
        cached[key].map { ($0, Date(timeIntervalSince1970: 1_796_000_000)) }
    }
    func renamePeer(id: String, name: String) async throws { record("rename:\(id):\(name)") }
    func removePeer(id: String) async throws {
        record("remove:\(id)")
        lock.withLock { peerList.removeAll { $0.id == id } }
    }
    func setPeerNotes(id: String, notes: String) async throws { record("notes:\(id)") }
    func setPeerNotification(id: String, enabled: Bool) async throws -> Bool {
        record("alert:\(id):\(enabled)")
        return enabled
    }
    func ping(id: String, count: Int) async throws -> PingSummary {
        record("ping:\(id)")
        return PingSummary(sent: 4, received: 4, averageMs: 12.25, lossPercent: 0)
    }
    func deleteAccount(confirmEmail: String, password: String) async throws {
        record("delete:\(confirmEmail):\(password)")
        if let deleteError { throw deleteError }
    }
    func subscribe(peerID: String) async { record("subscribe:\(peerID)") }
    func unsubscribe(peerID: String) async { record("unsubscribe:\(peerID)") }
}

@MainActor
final class FakeHost: ConsoleHost {
    var thisMacPublicKey: String?
    var tornDown = 0
    var opened: [URL] = []
    init(key: String?) { thisMacPublicKey = key }
    func tunnelAccountDeleted() async { tornDown += 1 }
    func open(_ url: URL) { opened.append(url) }
}

final class NullHTTP: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    var requested: [String] { lock.withLock { paths } }
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { paths.append(request.url?.path ?? "") }
        let headers = request.url?.path == "/api/session" ? ["Set-Cookie": "tenant_session=cookie-1; Path=/"] : [:]
        return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
    }
}

/// A transport that never connects (the fake API answers instead).
struct DeadTransport: ConsoleTransport {
    func send(_ text: String) async throws { throw ConsoleError.connectionLost }
    func receive() async throws -> String { throw ConsoleError.connectionLost }
    func close() async {}
}

@MainActor
struct Harness {
    let api = FakePortalAPI()
    let tokens: MemoryTokenStore
    let http = NullHTTP()
    let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("console-test-\(UUID().uuidString)")
    let host: FakeHost
    let session: ConsoleSession

    init(stored: StoredSession? = nil, macKey: String? = "MAC=") {
        tokens = MemoryTokenStore(session: stored, fingerprint: "fp-1")
        host = FakeHost(key: macKey)
        let connection = ConsoleConnection(connectTimeout: .milliseconds(50), makeTransport: { _ in DeadTransport() },
                                           sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let services = ConsoleServices(endpoints: .production, tokens: tokens,
                                       http: ConsoleHTTP(endpoints: .production, http: http, userAgent: "UA"),
                                       cache: ResponseCache(root: cacheRoot), connection: connection, api: api)
        session = ConsoleSession(services: services, strings: .english, host: host)
    }

    func event(_ json: String) -> ConsoleEvent {
        ConsoleEvent(type: "peer_event", payload: Data(json.utf8))
    }
}

@MainActor
@Suite struct ConsoleStoreTests {
    @Test func devicesLoadSearchSortAndLiveStatusById() async {
        let h = Harness()
        h.api.peerList = [
            Peer(id: "b", name: "Router", assignedIp: "10.0.0.10", isOnline: true),
            Peer(id: "a", name: "router", assignedIp: "10.0.0.9", isOnline: false),
            Peer(id: "c", name: "Camera", assignedIp: "10.0.0.2", isOnline: true, tags: ["cctv"]),
        ]
        let store = DevicesStore(session: h.session)
        await store.refresh()
        #expect(store.peers.value?.count == 3)
        // Same name: still two rows, ordered by id.
        #expect(store.visible.map(\.id) == ["c", "a", "b"])
        store.sortOrder = [KeyPathComparator(\Peer.sortIP)]
        #expect(store.visible.map(\.id) == ["c", "a", "b"])
        store.sortOrder = [KeyPathComparator(\Peer.sortIP, order: .reverse)]
        #expect(store.visible.map(\.id) == ["b", "a", "c"])
        store.sortOrder = [KeyPathComparator(\Peer.sortStatus)]
        #expect(store.visible.first?.isOnline == true && store.visible.last?.id == "a")
        store.search = "cctv"
        #expect(store.visible.map(\.id) == ["c"])
        store.search = ""

        store.apply(h.event(#"{"type":"status_change","peerId":"a","isOnline":true}"#))
        #expect(store.peers.value?.first { $0.id == "a" }?.isOnline == true)
        #expect(store.peers.value?.first { $0.id == "b" }?.isOnline == true)
    }

    @Test func aFailedRefreshKeepsTheLastValueAndFallsBackToTheCache() async throws {
        let h = Harness()
        h.api.peerList = [Peer(id: "a", name: "A")]
        let store = DevicesStore(session: h.session)
        await store.refresh()
        h.api.failReads = .connectionLost
        await store.refresh()
        #expect(store.peers.value?.map(\.id) == ["a"])
        #expect(store.peers.fromCache)
        #expect(store.peers.error == ConsoleStrings.english("error.offline"))

        // Nothing loaded yet: the disk cache fills in.
        let cold = Harness()
        cold.api.failReads = .timedOut
        cold.api.cached[.peers] = Data(#"{"peers":[{"id":"z","name":"Cached"}]}"#.utf8)
        let coldStore = DevicesStore(session: cold.session)
        await coldStore.refresh()
        #expect(coldStore.peers.value?.map(\.id) == ["z"])
        #expect(coldStore.peers.fromCache)
    }

    @Test func renameAndRemoveUpdateTheRowById() async {
        let h = Harness()
        h.api.peerList = [Peer(id: "a", name: "Old"), Peer(id: "b", name: "Other")]
        let store = DevicesStore(session: h.session)
        await store.refresh()
        await store.rename("a", to: "  New name ")
        #expect(store.peers.value?.first { $0.id == "a" }?.name == "New name")
        #expect(h.api.callLog.contains("rename:a:New name"))
        #expect(await store.remove("b"))
        #expect(store.peers.value?.map(\.id) == ["a"])
    }

    @Test func overviewCountsFollowStatusEventsAndFindThisMac() async {
        let h = Harness(macKey: "MAC=")
        h.api.summary = DashboardSummary(peersTotal: 3, peersOnline: 2)
        h.api.peerList = [
            Peer(id: "m", name: "This Mac", publicKey: "MAC=", isOnline: true),
            Peer(id: "r", name: "Router", isOnline: true),
            Peer(id: "x", name: "Off", isOnline: false),
        ]
        let store = OverviewStore(session: h.session)
        await store.refresh()
        #expect(store.summary.value?.peersOnline == 2)
        #expect(store.thisMac == .inAccount(h.api.peerList[0]))
        store.apply(h.event(#"{"type":"status_change","peerId":"x","isOnline":true}"#))
        #expect(store.summary.value?.peersOnline == 3)
        // A repeat of the same state does not count twice.
        store.apply(h.event(#"{"type":"status_change","peerId":"x","isOnline":true}"#))
        #expect(store.summary.value?.peersOnline == 3)
        store.apply(h.event(#"{"type":"status_change","peerId":"r","isOnline":false}"#))
        #expect(store.summary.value?.peersOnline == 2)

        let other = Harness(macKey: "ELSEWHERE=")
        other.api.peerList = h.api.peerList
        let otherStore = OverviewStore(session: other.session)
        await otherStore.refresh()
        #expect(otherStore.thisMac == .otherAccount)
    }

    @Test func deviceDetailSubscribesWhileOpenAndFollowsItsDevice() async throws {
        let h = Harness()
        h.api.peerList = [Peer(id: "p1", name: "Router", isOnline: true)]
        let store = DeviceDetailStore(peerID: "p1", session: h.session)
        let run = Task { await store.run() }
        try await waitUntil { store.peer.value != nil }
        #expect(h.api.callLog.contains("subscribe:p1"))
        store.apply(h.event(#"{"type":"status_change","peerId":"p1","isOnline":false}"#))
        #expect(store.peer.value?.isOnline == false)
        store.apply(h.event(#"{"type":"status_change","peerId":"other","isOnline":true}"#))
        #expect(store.peer.value?.isOnline == false)
        await store.ping()
        #expect(store.pingResult == "4 of 4 replies · 12.2 ms average" || store.pingResult == "4 of 4 replies · 12.3 ms average")
        await store.setAlert(true)
        #expect(store.peer.value?.notificationEnabled == true)
        run.cancel()
        try await waitUntil { h.api.callLog.contains("unsubscribe:p1") }
    }

    @Test func removingOnTheDetailPageDropsTheRowFromTheOpenDeviceList() async throws {
        let h = Harness(macKey: "MAC=")
        await h.session.start()
        h.api.peerList = [Peer(id: "a", name: "A"), Peer(id: "m", name: "Mac", publicKey: "MAC=")]
        let list = DevicesStore(session: h.session)
        let running = Task { await list.run() }
        defer { running.cancel() }
        try await waitUntil { list.peers.value?.count == 2 }
        // No event from the server: the detail page tells the open list.
        let detail = DeviceDetailStore(peerID: "m", session: h.session)
        await detail.refresh()
        #expect(detail.isThisMac)
        #expect(await detail.remove())
        #expect(h.api.callLog.contains("remove:m"))
        try await waitUntil { list.peers.value?.map(\.id) == ["a"] }
        #expect(!DeviceDetailStore(peerID: "a", session: h.session).isThisMac)
    }

    @Test func teardownEndsEveryScreensEventStream() async throws {
        let h = Harness()
        await h.session.start()
        let stream = h.session.events()
        let ended = Task { for await _ in stream {}; return true }
        await h.session.teardown()
        #expect(await ended.value)
        #expect(await h.session.services.connection.state == .closed)
    }

    /// Plan §4.4 end to end: opened offline with a stored session, the
    /// screens show the cache and writes are disabled.
    @Test func openedOfflineShowsTheCacheAndDisablesWrites() async throws {
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("console-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = ResponseCache(root: cacheRoot)
        cache.write(Data(#"{"peers":[{"id":"z","name":"Cached"}]}"#.utf8), tenant: "acme", key: ReadKey.peers.cacheKey)
        let connection = ConsoleConnection(connectTimeout: .milliseconds(50), makeTransport: { _ in DeadTransport() },
                                           sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let services = ConsoleServices(
            endpoints: .production,
            tokens: MemoryTokenStore(session: StoredSession(token: "cookie", expiresAt: nil, tenantID: "acme", email: "a@b.c")),
            http: ConsoleHTTP(endpoints: .production, http: NullHTTP(), userAgent: "UA"), cache: cache,
            connection: connection,
            api: LivePortalAPI(connection: connection, cache: cache, offlineWait: .milliseconds(100)))
        let session = ConsoleSession(services: services, strings: .english, host: FakeHost(key: nil))
        await session.start()
        #expect(session.phase == .signedIn)
        try await waitUntil { session.isOffline }
        #expect(!session.canWrite)
        let store = DevicesStore(session: session)
        await store.refresh()
        #expect(store.peers.value?.map(\.id) == ["z"])
        #expect(store.peers.fromCache)
        await session.teardown()
    }
}

@MainActor
@Suite struct SignInTests {
    @Test func totpThenSignedInStoresTheCookieInTheKeychain() async throws {
        let h = Harness()
        h.api.loginAnswers = [
            LoginResponse(requiresTotp: true, twoFaMethod: "totp"),
            LoginResponse(success: true, sessionToken: "hub-token", tenantId: "acme", email: "ana@example.com"),
        ]
        await h.session.start()
        let model = SignInModel(session: h.session)
        model.email = "ana@example.com"
        model.password = "pw"
        // The anonymous socket cannot connect here; the fake API answers.
        await model.apply(LoginOutcome.from(h.api.loginAnswers.removeFirst()), response: LoginResponse())
        #expect(model.step == .code(method: "totp", phoneLast4: "", tenantID: ""))
        await model.apply(LoginOutcome.from(h.api.loginAnswers.removeFirst()), response: LoginResponse())
        #expect(h.session.phase == .signedIn)
        #expect(h.tokens.load()?.token == "cookie-1")
        #expect(h.tokens.load()?.tenantID == "acme")
        #expect(h.http.requested.contains("/api/session"))
    }

    @Test func keepMeSignedInOffKeepsNothing() async {
        let h = Harness()
        await h.session.start()
        let model = SignInModel(session: h.session)
        model.keepSignedIn = false
        await model.apply(.signedIn(token: "hub", tenantID: "acme", email: "a@b.c"), response: LoginResponse())
        #expect(h.session.phase == .signedIn)
        #expect(h.tokens.load() == nil)
    }

    @Test func wrongCodeStaysOnTheCodeStepAndCaptchaAndPasskeyMap() async {
        let h = Harness()
        let model = SignInModel(session: h.session)
        await model.apply(.needsCode(method: "sms", phoneLast4: "1234", tenantID: ""), response: LoginResponse())
        await model.apply(.failed(message: "Invalid authenticator code", code: ""), response: LoginResponse())
        #expect(model.step == .code(method: "sms", phoneLast4: "1234", tenantID: ""))
        #expect(model.error == "Invalid authenticator code")
        await model.apply(.failed(message: "INVALID_CREDENTIALS", code: "INVALID_CREDENTIALS"), response: LoginResponse())
        #expect(model.error == "Wrong email or password.")
        await model.apply(.needsCaptcha(CaptchaProblem(problemId: "c", imageBase64: ""), sessionID: "ls", message: ""), response: LoginResponse())
        #expect(model.step == .captcha(CaptchaProblem(problemId: "c", imageBase64: ""), sessionID: "ls"))
        await model.apply(.needsPasskey, response: LoginResponse())
        #expect(model.step == .passkey)
        model.openPasskeyInBrowser()
        #expect(h.host.opened.last?.absoluteString == "https://console.wantastic.app/login?client=app-mac")
    }

    @Test func resendUsesSend2FACodeWhenTheAccountIsKnown() async {
        let h = Harness()
        let model = SignInModel(session: h.session)
        await model.apply(.needsCode(method: "whatsapp", phoneLast4: "9", tenantID: "acme"), response: LoginResponse())
        await model.resendCode()
        #expect(h.api.callLog.contains("send2FACode:whatsapp"))
        #expect(model.info == "A new code was sent.")
    }

    @Test func expiredStoredSessionShowsSignIn() async {
        let h = Harness(stored: StoredSession(token: "old", expiresAt: Date(timeIntervalSinceNow: -60), tenantID: "acme", email: "e"))
        await h.session.start()
        #expect(h.session.phase == .signedOut)
        #expect(h.tokens.load() == nil)
    }

    @Test func signOutForgetsTokenAndCacheButNotTheTunnel() async {
        let h = Harness()
        await h.session.start()
        await h.session.completeSignIn(token: "hub", tenantID: "acme", email: "a@b.c", keepSignedIn: true)
        h.session.services.cache.write(Data("x".utf8), tenant: "acme", key: "k")
        await h.session.signOut()
        #expect(h.session.phase == .signedOut)
        #expect(h.tokens.load() == nil)
        #expect(h.session.services.cache.read(tenant: "acme", key: "k") == nil)
        #expect(h.http.requested.contains("/api/logout"))
        #expect(h.host.tornDown == 0)
    }
}

@MainActor
@Suite struct AccountDeletionTests {
    private func signedIn(_ h: Harness) async {
        await h.session.start()
        await h.session.completeSignIn(token: "hub", tenantID: "acme", email: "ana@example.com", keepSignedIn: true)
    }

    @Test func buttonNeedsTheMatchingEmailAndThePassword() async {
        let h = Harness()
        let d = AccountDeletion(account: AccountInfo(email: "Owner@Example.com"), session: h.session)
        #expect(!d.canDelete)
        d.typedEmail = "someone@else.com"
        d.password = "pw"
        #expect(!d.canDelete)
        d.typedEmail = " owner@example.COM "
        #expect(d.canDelete)
        d.password = ""
        #expect(!d.canDelete)
    }

    @Test func passwordlessAccountsHideThePassword() {
        let h = Harness()
        let d = AccountDeletion(account: AccountInfo(email: "o@x.com", passwordless: true, ownEmail: "me@x.com"), session: h.session)
        #expect(!d.showsPassword)
        #expect(d.email == "me@x.com")
        d.typedEmail = "me@x.com"
        #expect(d.canDelete)
    }

    @Test func rateLimitShowsTheWait() async {
        let h = Harness()
        await signedIn(h)
        h.api.deleteError = .rateLimited("Too many password attempts. Please wait 600 seconds.", retryAfter: 600)
        let d = AccountDeletion(account: AccountInfo(email: "ana@example.com"), session: h.session)
        d.typedEmail = "ana@example.com"
        d.password = "pw"
        #expect(await d.delete() == false)
        #expect(d.error?.hasPrefix("Too many attempts. Try again in") == true)
        #expect(d.password.isEmpty)
        #expect(!d.offerBrowser)
        #expect(h.session.phase == .signedIn)
    }

    /// The hub refuses a typo as `success: false` with its own text
    /// (account_erasure.go): say so and let the user retype; the web console
    /// would refuse it the same way, so it is not offered.
    @Test func aWrongPasswordOrEmailIsNotAnOldServer() async {
        let h = Harness()
        await signedIn(h)
        for (refusal, shown) in [("Incorrect password", "Incorrect password."),
                                 ("The email does not match this account", "The email does not match this account.")] {
            h.api.deleteError = .refused(refusal)
            let d = AccountDeletion(account: AccountInfo(email: "ana@example.com"), session: h.session)
            d.typedEmail = "ana@example.com"
            d.password = "typo"
            #expect(await d.delete() == false)
            #expect(d.error == shown)
            #expect(!d.offerBrowser)
            #expect(d.password.isEmpty)
            #expect(h.session.phase == .signedIn)
        }
        #expect(h.host.tornDown == 0)
    }

    @Test func aHubWithoutTheMethodOffersTheWebConsole() async {
        let h = Harness()
        await signedIn(h)
        h.api.deleteError = .refused("METHOD_UNAVAILABLE")
        let d = AccountDeletion(account: AccountInfo(email: "ana@example.com"), session: h.session)
        d.typedEmail = "ana@example.com"
        d.password = "pw"
        #expect(await d.delete() == false)
        #expect(d.offerBrowser)
    }

    @Test func anOldServerOffersTheWebConsole() async {
        let h = Harness()
        await signedIn(h)
        h.api.deleteError = .refused("An unexpected error occurred. Please try again.")
        let d = AccountDeletion(account: AccountInfo(email: "ana@example.com"), session: h.session)
        d.typedEmail = "ana@example.com"
        d.password = "pw"
        #expect(await d.delete() == false)
        #expect(d.offerBrowser)
        d.openInBrowser()
        #expect(h.host.opened.last?.absoluteString == "https://console.wantastic.app/accounts/profile?client=app-mac")
    }

    @Test func successClearsEverythingAndSignsThisMacOutWhenItWasInTheAccount() async {
        let h = Harness(macKey: "MAC=")
        await signedIn(h)
        h.api.peerList = [Peer(id: "m", publicKey: "MAC=")]
        h.session.services.cache.write(Data("x".utf8), tenant: "acme", key: "k")
        let d = AccountDeletion(account: AccountInfo(email: "ana@example.com"), session: h.session)
        d.typedEmail = "ana@example.com"
        d.password = "pw"
        #expect(await d.delete())
        #expect(h.api.callLog.contains("delete:ana@example.com:pw"))
        #expect(h.tokens.load() == nil)
        #expect(h.session.services.cache.read(tenant: "acme", key: "k") == nil)
        #expect(h.host.tornDown == 1)
        #expect(h.session.phase == .deleted(macSignedOut: true))
    }

    @Test func aMacOfAnotherAccountKeepsItsTunnel() async {
        let h = Harness(macKey: "MAC=")
        await signedIn(h)
        h.api.peerList = [Peer(id: "x", publicKey: "OTHER=")]
        let d = AccountDeletion(account: AccountInfo(email: "ana@example.com", passwordless: true), session: h.session)
        d.typedEmail = "ana@example.com"
        #expect(await d.delete())
        #expect(h.api.callLog.contains("delete:ana@example.com:"))
        #expect(h.host.tornDown == 0)
        #expect(h.session.phase == .deleted(macSignedOut: false))
    }
}

@MainActor
func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<500 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("condition not met in time")
}
