import Foundation
import WantasticKit

/// The console socket's state, as the window shows it.
public enum ConnectionState: Sendable, Equatable {
    case idle
    case connecting
    /// Key exchange done. `signedIn`: the upgrade carried a valid session
    /// cookie (the console named the account).
    case ready(signedIn: Bool)
    /// Lost; the next try is in `retryIn`.
    case reconnecting(attempt: Int, retryIn: Duration)
    /// A reconnect with the session cookie came back anonymous: the session
    /// ended on the server (signed out elsewhere, expired, account deleted).
    case sessionEnded
    case closed
}

/// One console socket at a time, kept open: reconnects with backoff (1, 2,
/// 5, 10, 30 s, ±20 % jitter) when it drops, each time with a new key
/// exchange and cipher, replays the peer subscriptions, and merges every
/// connection's events into one stream. Calls in flight when it drops fail
/// with `connectionLost`.
public actor ConsoleConnection {
    public typealias TransportFactory = @Sendable (_ sessionToken: String?) -> any ConsoleTransport
    public typealias Sleeper = @Sendable (Duration) async throws -> Void

    private let makeTransport: TransportFactory
    private let sleep: Sleeper
    private let connectTimeout: Duration
    private var client: ConsoleClient?
    private var token: String?
    private var subscriptions: Set<String> = []
    private var generation = 0
    private var tasks: [Task<Void, Never>] = []
    private var waiters: [UUID: CheckedContinuation<ConsoleClient, Error>] = [:]
    private let eventSink: AsyncStream<ConsoleEvent>.Continuation
    private let stateSink: AsyncStream<ConnectionState>.Continuation

    /// The signed-in account: from the key exchange, or set after a login
    /// authenticated the socket in place.
    public private(set) var tenantID: String?
    public private(set) var state: ConnectionState = .idle

    /// Every connection's events, in arrival order.
    public nonisolated let events: AsyncStream<ConsoleEvent>
    /// State changes.
    public nonisolated let states: AsyncStream<ConnectionState>

    public init(connectTimeout: Duration = .seconds(20), makeTransport: @escaping TransportFactory,
                sleep: @escaping Sleeper = { try await Task.sleep(for: $0) }) {
        self.makeTransport = makeTransport
        self.sleep = sleep
        self.connectTimeout = connectTimeout
        let eventPair = AsyncStream<ConsoleEvent>.makeStream(bufferingPolicy: .bufferingNewest(512))
        events = eventPair.stream
        eventSink = eventPair.continuation
        let statePair = AsyncStream<ConnectionState>.makeStream(bufferingPolicy: .bufferingNewest(16))
        states = statePair.stream
        stateSink = statePair.continuation
    }

    /// The backoff before reconnect attempt `attempt` (0-based).
    public static func backoff(attempt: Int, jitter: Double = Double.random(in: -0.2...0.2)) -> Duration {
        let steps: [Double] = [1, 2, 5, 10, 30]
        let base = steps[min(max(attempt, 0), steps.count - 1)]
        return .milliseconds(Int((base * (1 + jitter) * 1000).rounded()))
    }

    /// Opens a new socket (closing the current one), with the session
    /// cookie when `token` is set, and waits for its key exchange. Returns
    /// the account the console named (nil: anonymous). When it cannot
    /// connect it keeps retrying in the background and throws.
    ///
    /// `knownTenant` is the account the stored session belongs to. With a
    /// token it stands as `tenantID` until a key exchange answers, so an
    /// app opened offline still finds that account's cached screens.
    @discardableResult
    public func open(token: String?, knownTenant: String? = nil) async throws -> String? {
        let gen = reset()
        self.token = token
        tenantID = token != nil ? knownTenant : nil
        set(.connecting)
        let c = ConsoleClient(transport: makeTransport(token))
        do {
            let tenant = try await c.connect(timeout: connectTimeout)
            guard gen == generation else {
                await c.close()
                throw ConsoleError.connectionLost
            }
            // A fresh key exchange is the authority on the account.
            tenantID = tenant
            adopt(c, tenant: tenant, gen: gen)
            return tenant
        } catch {
            await c.close()
            if gen == generation {
                startReconnecting(gen)
                // Calls waiting for this socket fail now (the screens show
                // their cache) instead of at their own timeout.
                failWaiters(.connectionLost)
            }
            throw error
        }
    }

    /// After `TenantLogin` succeeded on this socket: it is signed in now.
    public func signedInInPlace(tenantID: String) {
        self.tenantID = tenantID
        if case .ready = state { set(.ready(signedIn: true)) }
    }

    /// The ready client; waits up to `timeout` for a reconnect.
    public func currentClient(timeout: Duration = .seconds(20)) async throws -> ConsoleClient {
        if let client { return client }
        if state == .closed || state == .idle || state == .sessionEnded { throw ConsoleError.notReady }
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.expireWaiter(id)
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { waiters[id] = $0 }
    }

    /// Live updates for one device while its page is open
    /// (`subscribe_peer`); replayed after a reconnect.
    public func subscribe(peerID: String) async {
        subscriptions.insert(peerID)
        try? await client?.send(.subscribePeer, peerID: peerID)
    }

    public func unsubscribe(peerID: String) async {
        subscriptions.remove(peerID)
        try? await client?.send(.unsubscribePeer, peerID: peerID)
    }

    /// Closes the socket and stops reconnecting. The connection can be
    /// opened again (sign in after sign-out).
    public func close() async {
        reset()
        token = nil
        tenantID = nil
        subscriptions.removeAll()
        set(.closed)
    }

    /// Closes for good (the window closed): also ends `events` and
    /// `states`, so whoever iterates them stops and nothing keeps this
    /// connection alive.
    public func shutdown() async {
        await close()
        eventSink.finish()
        stateSink.finish()
    }

    // MARK: - Internals

    /// Ends the current connection and its tasks; returns the new generation.
    @discardableResult
    private func reset() -> Int {
        generation += 1
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        if let old = client {
            client = nil
            Task { await old.close() }
        }
        failWaiters(.notReady)
        return generation
    }

    private func adopt(_ c: ConsoleClient, tenant: String?, gen: Int) {
        client = c
        if let tenant { tenantID = tenant }
        set(.ready(signedIn: tenantID != nil))
        let forward = Task { [eventSink] in
            for await event in c.events { eventSink.yield(event) }
        }
        let monitor = Task { [weak self] in
            _ = await c.closed()
            await self?.lost(gen)
        }
        tasks += [forward, monitor]
        let ready = waiters
        waiters.removeAll()
        ready.values.forEach { $0.resume(returning: c) }
        let replay = subscriptions
        if !replay.isEmpty {
            Task {
                for peer in replay { try? await c.send(.subscribePeer, peerID: peer) }
            }
        }
    }

    private func lost(_ gen: Int) {
        guard gen == generation else { return }
        client = nil
        startReconnecting(gen)
    }

    private func startReconnecting(_ gen: Int) {
        // Reconnecting from now on, not from when the task first runs: a
        // read arriving in between waits only briefly (offline) instead of
        // a full connect timeout.
        set(.reconnecting(attempt: 1, retryIn: Self.backoff(attempt: 0, jitter: 0)))
        let task = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                if await self.reconnect(gen: gen, attempt: attempt) { return }
                attempt += 1
            }
        }
        tasks.append(task)
    }

    /// One reconnect attempt after its backoff; true when done (connected,
    /// session ended or superseded).
    private func reconnect(gen: Int, attempt: Int) async -> Bool {
        guard gen == generation else { return true }
        let delay = Self.backoff(attempt: attempt)
        set(.reconnecting(attempt: attempt + 1, retryIn: delay))
        do {
            try await sleep(delay)
        } catch {
            return true
        }
        guard gen == generation else { return true }
        let c = ConsoleClient(transport: makeTransport(token))
        do {
            let tenant = try await c.connect(timeout: connectTimeout)
            guard gen == generation else {
                await c.close()
                return true
            }
            if token != nil && tenant == nil {
                // The cookie no longer signs the socket in.
                await c.close()
                client = nil
                tenantID = nil
                failWaiters(.refused(ConsoleSessionText.expired))
                set(.sessionEnded)
                return true
            }
            adopt(c, tenant: tenant, gen: gen)
            return true
        } catch {
            await c.close()
            return gen != generation
        }
    }

    private func set(_ new: ConnectionState) {
        state = new
        stateSink.yield(new)
    }

    private func expireWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: ConsoleError.connectionLost)
    }

    private func failWaiters(_ error: ConsoleError) {
        let all = waiters
        waiters.removeAll()
        all.values.forEach { $0.resume(throwing: error) }
    }
}

/// The console's sanitised texts the app reacts to (tenant_proxy.go
/// `sanitizeClientError`).
public enum ConsoleSessionText {
    public static let expired = "Your session has expired. Please sign in again."
    public static let authenticationRequired = "Authentication required."
    /// `DeleteTenantAccount`'s refusals of the typed confirmation, sent as
    /// `success: false` with this message (hub account_erasure.go).
    public static let incorrectPassword = "Incorrect password"
    public static let emailMismatch = "The email does not match this account"
    /// The proxy's generic error, also what an old portal or hub answers
    /// for a method it does not have (`unknown method`, `Unimplemented`).
    public static let unexpected = "An unexpected error occurred. Please try again."
    /// The portal's stable code for a method the hub behind it predates
    /// (tenant_proxy.go `METHOD_UNAVAILABLE`).
    public static let methodUnavailable = "METHOD_UNAVAILABLE"
}

extension ConsoleError {
    /// The console says the session is gone: sign in again.
    public var isSessionEnded: Bool {
        guard case .refused(let text) = self else { return false }
        return text == ConsoleSessionText.expired || text == ConsoleSessionText.authenticationRequired
            || text == "SESSION_EXPIRED" || text == "SESSION_INVALID" || text == "UNAUTHORIZED"
    }

    /// The server refused the typed password or email of a confirmation
    /// (account deletion): the user can correct it, nothing else helps.
    public var isCredentialsError: Bool {
        guard case .refused(let text) = self else { return false }
        return text == ConsoleSessionText.incorrectPassword || text == ConsoleSessionText.emailMismatch
    }

    /// Whether a retry can help (the socket dropped or timed out).
    public var isTransient: Bool {
        switch self {
        case .connectionLost, .timedOut, .notReady: return true
        default: return false
        }
    }
}
