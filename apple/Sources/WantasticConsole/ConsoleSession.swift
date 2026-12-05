import Foundation
import Observation
import os
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

/// What the console window needs from the app around it.
@MainActor
public protocol ConsoleHost: AnyObject {
    /// This Mac's WireGuard public key while its tunnel is signed in to an
    /// account; nil otherwise.
    var thisMacPublicKey: String? { get }
    /// The console account was deleted and this Mac was one of its devices:
    /// disconnect the tunnel, remove the core's config.conf and the claim
    /// key it signed in with (device-claim-key.json; the hub revoked that
    /// key) and return the tray to "Log in" with a new claim key.
    func tunnelAccountDeleted() async
    func open(_ url: URL)
}

/// The services one console window runs on.
public struct ConsoleServices: Sendable {
    public var endpoints: ConsoleEndpoints
    public var tokens: any ConsoleTokenStore
    public var http: ConsoleHTTP
    public var cache: ResponseCache
    public var connection: ConsoleConnection
    public var api: any PortalAPI

    public init(endpoints: ConsoleEndpoints, tokens: any ConsoleTokenStore, http: ConsoleHTTP, cache: ResponseCache,
                connection: ConsoleConnection, api: any PortalAPI) {
        self.endpoints = endpoints
        self.tokens = tokens
        self.http = http
        self.cache = cache
        self.connection = connection
        self.api = api
    }

    /// The real services: the console websocket, the Keychain and the App
    /// Group cache. In Debug builds only, `WANTASTIC_CONSOLE_URL` points them
    /// at a staging or local portal (ConsoleEndpoints.resolve).
    public static func live(appVersion: String) -> ConsoleServices {
        let endpoints = ConsoleEndpoints.resolve()
        let userAgent = ConsoleEndpoints.userAgent(appVersion: appVersion)
        let connection = ConsoleConnection { token in
            URLSessionConsoleTransport(url: endpoints.websocket, origin: endpoints.origin, userAgent: userAgent,
                                       sessionToken: token)
        }
        let cache = ResponseCache(root: ResponseCache.appGroupRoot())
        return ConsoleServices(endpoints: endpoints, tokens: KeychainTokenStore(),
                               http: ConsoleHTTP(endpoints: endpoints, userAgent: userAgent), cache: cache,
                               connection: connection, api: LivePortalAPI(connection: connection, cache: cache))
    }
}

/// One console window's session: whether it is signed in, the socket's
/// state, the account, and the events every screen listens to.
@MainActor
@Observable
public final class ConsoleSession {
    public enum Phase: Equatable, Sendable {
        case starting
        case signedOut
        case signedIn
        /// The account was deleted; `macSignedOut` when this Mac's tunnel
        /// was signed out with it.
        case deleted(macSignedOut: Bool)
    }

    public private(set) var phase: Phase = .starting
    public private(set) var connection: ConnectionState = .idle
    public private(set) var tenantID: String?
    public private(set) var email = ""
    /// A one-line notice for the sign-in screen ("Your session has ended").
    public var notice: String?
    /// Bumped by Refresh (⌘R); screens reload when it changes.
    public private(set) var refreshToken = 0
    /// A sidebar section to show, set from outside the window (the tray's
    /// About › "Delete account…" asks for `.account`); the split view
    /// selects it and clears it.
    public var requestedSection: ConsoleSection?
    /// A device (console peer id) to open, set from outside the Console tab
    /// (the iPhone app's search and "Open in Console"); cleared once shown.
    public var requestedDevice: String?

    /// Whether a console sign-in is saved and not expired. Reads the
    /// Keychain only; nothing touches the network.
    public static func hasStoredSession(_ tokens: any ConsoleTokenStore = KeychainTokenStore()) -> Bool {
        guard let stored = tokens.load() else { return false }
        return !stored.isExpired()
    }

    public let strings: ConsoleStrings
    public let services: ConsoleServices
    public var api: any PortalAPI { services.api }
    @ObservationIgnored public weak var host: (any ConsoleHost)?

    @ObservationIgnored private var listeners: [UUID: AsyncStream<ConsoleEvent>.Continuation] = [:]
    @ObservationIgnored private var pumps: [Task<Void, Never>] = []
    @ObservationIgnored private var token: String?
    @ObservationIgnored private let logger = Logger(subsystem: AppIdentity.appBundleID, category: "console")

    /// The portal session the console signed in with (the backup
    /// downloads send it, as the web's cookie).
    public var sessionToken: String? { token }

    /// Backup file downloads over HTTP with this session (DEVICE_PARITY.md).
    public var snapshotDownloads: SnapshotDownloadClient {
        SnapshotDownloadClient(endpoints: services.endpoints) { [weak self] in
            await MainActor.run { self?.sessionToken }
        }
    }

    public init(services: ConsoleServices, strings: ConsoleStrings, host: (any ConsoleHost)? = nil) {
        self.services = services
        self.strings = strings
        self.host = host
    }

    /// Signs in again with the Keychain's session when it is still valid;
    /// otherwise shows sign-in. Nothing touches the network before this.
    public func start() async {
        guard phase == .starting, pumps.isEmpty else { return }
        startPumps()
        guard let stored = services.tokens.load() else {
            phase = .signedOut
            return
        }
        if stored.isExpired() {
            services.tokens.clear()
            phase = .signedOut
            return
        }
        token = stored.token
        tenantID = stored.tenantID
        email = stored.email
        do {
            let tenant = try await services.connection.open(token: stored.token, knownTenant: stored.tenantID)
            if let tenant {
                tenantID = tenant
                phase = .signedIn
            } else {
                await sessionEnded()
            }
        } catch {
            // Offline: show the cached screens; the connection keeps trying.
            logger.info("console offline at start")
            phase = .signedIn
        }
    }

    /// The anonymous socket sign-in runs on; opened on first use.
    public func ensureSocket() async throws {
        switch await services.connection.state {
        case .ready, .connecting, .reconnecting:
            _ = try await services.connection.currentClient()
        default:
            try await services.connection.open(token: nil)
        }
    }

    /// A successful `TenantLogin` signed the socket in: make the portal
    /// session (the cookie), keep it, and reconnect with it so live events
    /// start.
    public func completeSignIn(token hubToken: String, tenantID: String, email: String, keepSignedIn: Bool) async {
        await services.connection.signedInInPlace(tenantID: tenantID)
        self.tenantID = tenantID
        self.email = email
        notice = nil
        phase = .signedIn
        do {
            let session = try await services.http.createSession(grpcSessionToken: hubToken, tenantID: tenantID,
                                                                email: email, rememberMe: keepSignedIn)
            token = session.token
            if keepSignedIn {
                try? services.tokens.save(session)
            }
            _ = try? await services.connection.open(token: session.token)
        } catch {
            // The socket stays signed in in place; live events need the
            // cookie, so the screens refresh on demand only.
            logger.error("portal session: \(String(describing: error), privacy: .public)")
        }
    }

    /// The one-sign-in hand-off (I-D2) produced a console session: keep it
    /// and connect with it, as a stored session at launch.
    public func adopt(_ session: StoredSession) async {
        try? services.tokens.save(session)
        token = session.token
        tenantID = session.tenantID
        email = session.email
        notice = nil
        if pumps.isEmpty { startPumps() }
        phase = .signedIn
        do {
            if let tenant = try await services.connection.open(token: session.token, knownTenant: session.tenantID) {
                tenantID = tenant
            } else {
                await sessionEnded()
            }
        } catch {
            logger.info("console offline after the hand-off")
        }
    }

    #if DEBUG
    /// UI tests only (the iOS app's `-UITestFixtures`, Debug builds): signed
    /// in and online over a fake `PortalAPI`, with no socket, Keychain or
    /// network. Compiled out of Release.
    public func signInForUITests(tenantID: String, email: String) {
        self.tenantID = tenantID
        self.email = email
        notice = nil
        connection = .ready(signedIn: true)
        phase = .signedIn
    }
    #endif

    /// Signs this console out (this account only). The Mac's tunnel is a
    /// separate sign-in and stays as it is.
    public func signOut() async {
        if let token { await services.http.logout(token: token) }
        await endLocalSession()
        phase = .signedOut
    }

    /// After a successful deletion: forget the session and cache, and when
    /// this Mac was a device of the account, sign its tunnel out too.
    public func accountDeleted(macWasInAccount: Bool) async {
        await endLocalSession()
        services.cache.clearAll()
        if macWasInAccount { await host?.tunnelAccountDeleted() }
        phase = .deleted(macSignedOut: macWasInAccount)
    }

    /// Back to sign-in after the deletion notice.
    public func acknowledgeDeletion() {
        phase = .signedOut
    }

    /// A call failed: when the console says the session is gone, sign in again.
    public func handle(_ error: Error) {
        if let e = error as? ConsoleError, e.isSessionEnded {
            Task { await sessionEnded() }
        }
    }

    public func refresh() {
        refreshToken &+= 1
    }

    /// The window closed: stop following the connection, end every
    /// screen's event stream and shut the socket down for good (its event
    /// and state streams end too, so no task outlives the window). The
    /// session is not used again (the next window makes a new one).
    public func teardown() async {
        pumps.forEach { $0.cancel() }
        pumps.removeAll()
        let open = listeners
        listeners.removeAll()
        open.values.forEach { $0.finish() }
        await services.connection.shutdown()
    }

    /// Events for one listener (a screen's `.task`); ends when it stops.
    public func events() -> AsyncStream<ConsoleEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ConsoleEvent>.makeStream(bufferingPolicy: .bufferingNewest(128))
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.listeners.removeValue(forKey: id) }
        }
        return stream
    }

    /// A device was removed from this window: every open screen hears it
    /// as a `peer_removed` event, as if the console had sent it.
    public func peerRemoved(_ peerID: String) {
        guard let payload = try? JSONSerialization.data(withJSONObject: ["type": PeerEventKind.removed, "peerId": peerID])
        else { return }
        let event = ConsoleEvent(type: "peer_event", payload: payload)
        listeners.values.forEach { $0.yield(event) }
    }

    /// Writes need the socket: while offline (cached screens) they are
    /// disabled, with `conn.offlineWrites` as their tooltip.
    public var canWrite: Bool { !isOffline }

    /// Opens the web console page with the app-session marker
    /// (`client=app-ios` / `app-mac`, I-D4), so the visit shows no purchase
    /// UI. The endpoints' base is always the console, staging included.
    public func open(_ page: WebPage) {
        if page == .billing {
            // Unmarked: the console keeps app sessions away from checkout.
            host?.open(services.endpoints.web(page))
            return
        }
        host?.open(ConsoleLink.marked(services.endpoints.web(page), force: true))
    }

    public var thisMacPublicKey: String? { host?.thisMacPublicKey }

    /// Whether this Mac is one of the account's devices, judged from a
    /// fresh device list (else the cached one). Unknown counts as no, so a
    /// Mac signed in to another account is never signed out.
    public func isThisMacInAccount() async -> Bool {
        guard let key = thisMacPublicKey, !key.isEmpty else { return false }
        if let peers = try? await api.peers() {
            return peers.contains { $0.publicKey == key }
        }
        if let cached = await api.lastGood(.peers, PortalDecode.peers) {
            return cached.value.contains { $0.publicKey == key }
        }
        return false
    }

    /// The socket is down and the screens show cached data.
    public var isOffline: Bool {
        switch connection {
        case .reconnecting, .connecting: return phase == .signedIn
        default: return false
        }
    }

    // MARK: - Internals

    private func startPumps() {
        let connection = services.connection
        pumps.append(Task { [weak self] in
            for await state in connection.states {
                guard let self, !Task.isCancelled else { return }
                let was = self.connection
                self.connection = state
                if state == .sessionEnded { await self.sessionEnded() }
                // Back online after showing cached data: reload the screens
                // (events were missed while the socket was down).
                if case .reconnecting = was, case .ready = state, self.phase == .signedIn { self.refresh() }
            }
        })
        pumps.append(Task { [weak self] in
            for await event in connection.events {
                guard let self, !Task.isCancelled else { return }
                self.listeners.values.forEach { $0.yield(event) }
            }
        })
    }

    private func sessionEnded() async {
        guard phase != .signedOut else { return }
        await endLocalSession()
        notice = strings("signin.sessionEnded")
        phase = .signedOut
    }

    private func endLocalSession() async {
        services.tokens.clear()
        if let tenantID { services.cache.clear(tenant: tenantID) }
        token = nil
        tenantID = nil
        email = ""
        await services.connection.close()
    }
}
