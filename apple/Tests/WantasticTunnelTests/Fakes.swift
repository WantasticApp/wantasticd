import Foundation
import os
import Testing
@testable import WantasticTunnel

/// A core that records calls and serves canned settings and replies.
final class FakeCoreEngine: CoreEngine {
    struct State {
        var started: (config: String, tunFD: Int32, stateDir: String)?
        var stopCount = 0
        var requests: [String] = []
        var settingsJSON: String? = nil
        var startError: CoreEngineError?
        var handler: (@Sendable (CoreEvent) -> Void)?
        /// Called inside `start`, before it returns.
        var duringStart: (@Sendable () -> Void)?
        var reply: @Sendable (String) -> String? = { _ in #"{"ok":true}"# }
    }

    let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(settings: String? = nil) {
        state.withLockUnchecked { $0.settingsJSON = settings }
    }

    func start(config: String, tunFD: Int32, stateDir: String) throws {
        let (error, during) = state.withLockUnchecked { s in
            s.started = (config, tunFD, stateDir)
            return (s.startError, s.duringStart)
        }
        if let error { throw error }
        during?()
    }

    func stop() { state.withLockUnchecked { $0.stopCount += 1 } }

    func request(_ json: String) -> String? {
        let reply = state.withLockUnchecked { s in
            s.requests.append(json)
            return s.reply
        }
        return reply(json)
    }

    func networkSettings() -> String? { state.withLockUnchecked { $0.settingsJSON } }

    func setEventHandler(_ handler: (@Sendable (CoreEvent) -> Void)?) {
        state.withLockUnchecked { $0.handler = handler }
    }

    /// Changes the settings and fires the event, as the core does.
    func publish(settings: String) {
        let handler = state.withLockUnchecked { s in
            s.settingsJSON = settings
            return s.handler
        }
        handler?(.settings)
    }

    var hasHandler: Bool { state.withLockUnchecked { $0.handler != nil } }
}

/// Records what the session applies, mapping each through
/// NetworkSettingsMapper the way the provider does.
final class RecordingApplier: TunnelSettingsApplier {
    private let lock = OSAllocatedUnfairLock(initialState: [NetworkSettings]())
    var applied: [NetworkSettings] { lock.withLock { $0 } }

    func apply(_ settings: NetworkSettings) async throws {
        _ = try NetworkSettingsMapper.map(settings)
        lock.withLock { $0.append(settings) }
    }
}

/// Records what the session applies and, after `hold()`, keeps each apply
/// waiting until `release()`, like a slow `setTunnelNetworkSettings`.
final class GatedApplier: TunnelSettingsApplier {
    private struct State {
        var started: [NetworkSettings] = []
        var open = true
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())
    /// Every apply that began, finished or not.
    var started: [NetworkSettings] { lock.withLockUnchecked { $0.started } }

    func apply(_ settings: NetworkSettings) async throws {
        _ = try NetworkSettingsMapper.map(settings)
        await withCheckedContinuation { continuation in
            let go = lock.withLockUnchecked { s in
                s.started.append(settings)
                if !s.open { s.waiting.append(continuation) }
                return s.open
            }
            if go { continuation.resume() }
        }
    }

    func hold() { lock.withLockUnchecked { $0.open = false } }

    func release() {
        let waiting = lock.withLockUnchecked { s in
            s.open = true
            defer { s.waiting = [] }
            return s.waiting
        }
        waiting.forEach { $0.resume() }
    }
}

/// Polls until `condition` holds or about two seconds pass.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// A path source the test drives: `push` delivers an update on the
/// watcher's queue, as `NWPathMonitor` does. Like `SystemNetworkPathSource`
/// it starts again after `cancel`, but not while it is running.
final class FakePathSource: NetworkPathSource, @unchecked Sendable {
    private struct State {
        var queue: DispatchQueue?
        var handler: (@Sendable (NetworkPathSnapshot) -> Void)?
        var cancelled = false
        var starts = 0
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())
    var isStarted: Bool { lock.withLockUnchecked { $0.handler != nil && !$0.cancelled } }
    var isCancelled: Bool { lock.withLockUnchecked { $0.cancelled } }
    var starts: Int { lock.withLockUnchecked { $0.starts } }

    func start(queue: DispatchQueue, _ handler: @escaping @Sendable (NetworkPathSnapshot) -> Void) {
        let running = lock.withLockUnchecked { s in
            let running = s.handler != nil && !s.cancelled
            s.queue = queue
            s.handler = handler
            s.cancelled = false
            s.starts += 1
            return running
        }
        #expect(!running, "started again without cancel")
    }

    func cancel() { lock.withLockUnchecked { $0.cancelled = true } }

    func push(_ snapshot: NetworkPathSnapshot) {
        let (queue, handler) = lock.withLockUnchecked { ($0.queue, $0.handler) }
        queue?.async { handler?(snapshot) }
    }
}
