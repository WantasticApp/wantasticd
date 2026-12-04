import Foundation
import WantasticKit
import os

/// Applies settings to the tunnel interface. The provider does it with
/// `setTunnelNetworkSettings`; tests record the calls.
public protocol TunnelSettingsApplier: AnyObject, Sendable {
    func apply(_ settings: NetworkSettings) async throws
}

/// The provider's logic without NetworkExtension: starts the core on the
/// utun fd, keeps the interface settings in step with the core, forwards app
/// requests and stops the core.
public actor TunnelSession {
    private let engine: any CoreEngine
    private let findTunFD: @Sendable () -> Int32?
    private weak var applier: (any TunnelSettingsApplier)?
    private let logger = Logger(subsystem: AppIdentity.tunnelBundleID, category: "session")

    private var running = false
    /// The start in flight. `stop` cancels it and waits for it before it
    /// stops the core, so a stop never lands between `wt_start` returning
    /// and the session noticing.
    private var startTask: Task<Void, Error>?
    private var stopping = false
    // Re-applies are coalesced: events that arrive while an apply is in
    // flight set `pending`, and the running loop reads the core once more.
    // `stop` waits for the loop, so no apply outlives it.
    private var applyTask: Task<Void, Error>?
    private var pending = false
    /// The settings last handed to the applier, nil before the first apply
    /// and after stop.
    public private(set) var applied: NetworkSettings?
    /// Path updates for `network.changed`; nil sends none (tests).
    private let pathSource: (any NetworkPathSource)?
    private let pathDebounce: DispatchTimeInterval
    private var pathWatcher: NetworkPathWatcher?

    public init(
        engine: any CoreEngine,
        findTunFD: @escaping @Sendable () -> Int32? = { TunnelFileDescriptor.find() },
        pathSource: (any NetworkPathSource)? = nil,
        pathDebounce: DispatchTimeInterval = .seconds(1)
    ) {
        self.engine = engine
        self.findTunFD = findTunFD
        self.pathSource = pathSource
        self.pathDebounce = pathDebounce
    }

    /// Starts the core and applies its first settings. Throws if the session
    /// is already starting or running, no utun fd exists, the core refuses
    /// the config, or the settings cannot be applied (the core is stopped
    /// again in that case). Throws `CancellationError` when `stop` came
    /// first; that stop then also stops the core.
    public func start(config: String, stateDir: String, applier: any TunnelSettingsApplier) async throws {
        guard startTask == nil, !running, !stopping else { throw TunnelConfiguration.Failure.alreadyRunning }
        let task = Task { try await self.run(config: config, stateDir: stateDir, applier: applier) }
        startTask = task
        try await task.value
    }

    private func run(config: String, stateDir: String, applier: any TunnelSettingsApplier) async throws {
        defer { startTask = nil }
        self.applier = applier

        // NetworkExtension may create the utun only once settings were set
        // (WireGuardKit applies settings first); the core's settings exist
        // only after it starts, so apply placeholder settings to get the fd.
        var fd = findTunFD()
        if fd == nil {
            logger.info("no utun fd yet; applying placeholder settings")
            try await applier.apply(NetworkSettings())
            try Task.checkCancellation()
            fd = findTunFD()
        }
        guard let fd else { throw TunnelConfiguration.Failure.noTunnelFD }

        // Registered before start: the core may report settings while starting.
        engine.setEventHandler { [weak self] event in
            guard let self else { return }
            Task { await self.handle(event) }
        }
        let engine = engine
        do {
            try await Self.offPool { try engine.start(config: config, tunFD: fd, stateDir: stateDir) }
        } catch {
            engine.setEventHandler(nil)
            throw error
        }
        // A stop that came while the core was starting stops it once this
        // returns.
        try Task.checkCancellation()
        running = true
        logger.info("core started on fd \(fd)")

        do {
            try await applySettings()
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            logger.error("applying the first settings failed: \(String(describing: error), privacy: .public)")
            await shutDown()
            throw error
        }
        startPathWatcher()
    }

    private func startPathWatcher() {
        guard let pathSource, pathWatcher == nil else { return }
        let watcher = NetworkPathWatcher(source: pathSource, debounce: pathDebounce) { [weak self] reason in
            guard let self else { return }
            Task { await self.networkChanged(reason: reason) }
        }
        pathWatcher = watcher
        watcher.start()
    }

    /// The request sent when the network path changed; reason says what
    /// moved, for the core's log and diagnostics.
    static func networkChangedRequest(reason: String) -> String {
        let object: [String: String] = ["op": "network.changed", "reason": reason]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return #"{"op":"network.changed"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Tells the core the network path changed, so it gathers its P2P
    /// candidates and punches again now instead of on its next timer.
    func networkChanged(reason: String) async {
        guard running else { return }
        logger.info("network path changed: \(reason, privacy: .public)")
        let reply = await request(Data(Self.networkChangedRequest(reason: reason).utf8))
        let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any]
        if object?["ok"] as? Bool != true {
            logger.error("network.changed: \(String(decoding: reply, as: UTF8.self), privacy: .public)")
        }
    }

    public func stop() async {
        stopping = true
        defer { stopping = false }
        running = false
        pending = false
        engine.setEventHandler(nil)
        // A start in flight gives up at its next step; an apply in flight is
        // left to finish so the system is not still applying after stop.
        if let startTask {
            startTask.cancel()
            _ = await startTask.result
        }
        if let applyTask {
            _ = await applyTask.result
        }
        await shutDown()
    }

    private func shutDown() async {
        running = false
        pending = false
        engine.setEventHandler(nil)
        pathWatcher?.stop()
        pathWatcher = nil
        let engine = engine
        await Self.offPool { engine.stop() }
        applied = nil
        logger.info("core stopped")
    }

    /// Forwards an app message (request JSON, CONTRACT.md A.6) to the core
    /// and returns its reply. Not isolated: a slow `ping` must not hold up
    /// `status` polls.
    public nonisolated func request(_ message: Data) async -> Data {
        guard let json = String(data: message, encoding: .utf8) else {
            return Self.errorReply("request is not UTF-8")
        }
        // The extension's own memory: answered here, the core is not asked.
        if HostMemoryProbe.matches(json) { return Data(HostMemoryProbe.reply().utf8) }
        let engine = engine
        let reply = await Self.offPool { engine.request(json) }
        guard let reply else { return Self.errorReply("no reply from the core") }
        return Data(reply.utf8)
    }

    func handle(_ event: CoreEvent) async {
        // `start` applies once the core is up, which covers settings events
        // fired while it starts.
        guard event == .settings, running else { return }
        do {
            try await applySettings()
        } catch {
            logger.error("re-applying settings failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Applies the core's current settings, or, when an apply is already in
    /// flight, leaves them pending for it and returns.
    private func applySettings() async throws {
        pending = true
        guard applyTask == nil else { return }
        let task = Task { try await self.applyPending() }
        applyTask = task
        try await task.value
    }

    private func applyPending() async throws {
        // Cleared here, in the same step as the last `pending` check, so an
        // event arriving after it starts a new loop.
        defer { applyTask = nil }
        let engine = engine
        do {
            while pending, running {
                pending = false
                guard let json = await Self.offPool({ engine.networkSettings() }) else {
                    throw NetworkSettingsError.unreadable("the core returned no settings")
                }
                let settings = try NetworkSettingsMapper.decode(json)
                // Applying makes the system reassert the tunnel; skip no-ops.
                if settings == applied { continue }
                guard let applier else { return }
                try await applier.apply(settings)
                // `stop` may have come while the system applied them.
                if running { applied = settings }
            }
        } catch {
            // A change that arrived during the failed apply goes with it;
            // the core's next settings event reads the core again.
            pending = false
            throw error
        }
    }

    static func errorReply(_ message: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": message])) ?? Data()
    }

    /// Runs a blocking core call on a dispatch queue instead of a Swift
    /// concurrency thread.
    private static func offPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    private static func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }
}
