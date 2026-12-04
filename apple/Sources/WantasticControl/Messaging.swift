import Foundation
import WantasticKit
import NetworkExtension

/// Why a request to the tunnel did not produce a result.
public enum ControlError: Error, Equatable, Sendable, LocalizedError {
    /// The VPN configuration could not be loaded or saved (not installed, or
    /// the user declined it).
    case notInstalled(String)
    /// The tunnel is not running, so there is no core to ask.
    case tunnelNotRunning
    /// The tunnel did not come up in time.
    case startTimedOut
    /// The extension did not answer in time.
    case timedOut
    /// The extension answered nothing.
    case noReply
    /// The reply was not the JSON the op returns.
    case badReply
    /// The core refused the request; the text is safe to show.
    case refused(String)
    /// The VPN configuration was removed or replaced since it was loaded;
    /// load it again.
    case configurationGone

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let why): return why.isEmpty ? "VPN configuration not installed" : why
        case .tunnelNotRunning: return "tunnel not running"
        case .startTimedOut: return "the tunnel did not start"
        case .timedOut: return "no answer from the tunnel"
        case .noReply: return "empty answer from the tunnel"
        case .badReply: return "unexpected answer from the tunnel"
        case .refused(let text): return text
        case .configurationGone: return "VPN configuration changed; try again"
        }
    }
}

/// Carries one request to the packet tunnel extension and returns its reply.
/// `SessionMessaging` is the real one; tests use a fake.
@MainActor
public protocol ProviderMessaging: AnyObject {
    func send(_ message: Data, timeout: Duration) async throws -> Data
}

/// The VPN connection's state, as `NEVPNStatus` reports it.
public enum TunnelStatus: Equatable, Sendable {
    case invalid
    case disconnected
    case connecting
    case connected
    case reasserting
    case disconnecting

    /// The extension runs and answers requests.
    public var isUp: Bool { self == .connected || self == .reasserting }

    init(_ status: NEVPNStatus) {
        switch status {
        case .connecting: self = .connecting
        case .connected: self = .connected
        case .reasserting: self = .reasserting
        case .disconnecting: self = .disconnecting
        case .disconnected: self = .disconnected
        default: self = .invalid
        }
    }
}

/// The tunnel's VPN configuration and connection. `SystemTunnel` wraps
/// `NETunnelProviderManager`; tests use a fake.
@MainActor
public protocol TunnelManaging: AnyObject {
    var status: TunnelStatus { get }
    /// Called on the main actor whenever `status` changes.
    var onStatusChange: (@MainActor (TunnelStatus) -> Void)? { get set }
    /// The channel to the running extension.
    var messaging: any ProviderMessaging { get }
    /// Starts the extension, with config (the account configuration JSON)
    /// as its "config" start option when set; without it the core uses the
    /// configuration it keeps. Throws `ControlError.configurationGone` when
    /// the configuration no longer exists, so the caller can load it again.
    func start(config: String?) async throws
    func stop()
}

/// `ProviderMessaging` over `NETunnelProviderSession.sendProviderMessage`.
@MainActor
public final class SessionMessaging: ProviderMessaging {
    private let session: NETunnelProviderSession

    public init(session: NETunnelProviderSession) {
        self.session = session
    }

    public func send(_ message: Data, timeout: Duration) async throws -> Data {
        let once = ResumeOnce()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.set(continuation)
                // Cancelled before it was sent: nothing to wait for.
                if once.isDone { return }
                do {
                    // NetworkExtension calls this on its own queue, so it must
                    // not inherit the main actor's isolation.
                    try session.sendProviderMessage(message) { @Sendable reply in
                        if let reply {
                            once.resume(.success(reply))
                        } else {
                            once.resume(.failure(ControlError.noReply))
                        }
                    }
                } catch {
                    once.resume(.failure(error))
                    return
                }
                // A wedged extension never answers; give up after timeout so a
                // caller (and the menu) can never hang on it. The reply
                // cancels this wait.
                once.setTimeout(Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    once.resume(.failure(ControlError.timedOut))
                })
            }
        } onCancel: {
            once.resume(.failure(CancellationError()))
        }
    }
}

/// Resumes a continuation exactly once, whichever of the reply, the timeout
/// and the caller's cancellation comes first. A result that arrives before
/// the continuation is set is kept and delivered by `set`.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var early: Result<Data, Error>?
    private var done = false
    private var timeout: Task<Void, Never>?

    var isDone: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }

    func set(_ c: CheckedContinuation<Data, Error>) {
        lock.lock()
        if let r = early {
            early = nil
            lock.unlock()
            c.resume(with: r)
            return
        }
        continuation = c
        lock.unlock()
    }

    func setTimeout(_ t: Task<Void, Never>) {
        lock.lock()
        let finished = done
        if !finished { timeout = t }
        lock.unlock()
        if finished { t.cancel() }
    }

    func resume(_ result: Result<Data, Error>) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        let c = continuation
        continuation = nil
        if c == nil { early = result }
        let t = timeout
        timeout = nil
        lock.unlock()
        t?.cancel()
        c?.resume(with: result)
    }
}

/// The Wantastic packet tunnel's configuration in the system, loaded at
/// launch and created on the first start.
@MainActor
public final class SystemTunnel: TunnelManaging {
    /// The extension's bundle identifier (placeholder until the Xcode
    /// project fixes the team and bundle IDs).
    public static let defaultProviderBundleID = AppIdentity.tunnelBundleID
    /// The start option carrying the account configuration
    /// (WantasticTunnel's TunnelConfiguration.configOption).
    public static let configOption = "config"

    public let manager: NETunnelProviderManager
    public var onStatusChange: (@MainActor (TunnelStatus) -> Void)?
    public private(set) var status: TunnelStatus
    // Removed in deinit, which is not isolated; NotificationCenter is
    // thread-safe.
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    init(manager: NETunnelProviderManager) {
        self.manager = manager
        self.status = TunnelStatus(manager.connection.status)
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: manager.connection, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.statusChanged() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func statusChanged() {
        let now = TunnelStatus(manager.connection.status)
        guard now != status else { return }
        status = now
        onStatusChange?(now)
    }

    /// Loads Wantastic's VPN configuration; nil when there is none. With
    /// create, makes and saves it when there is none (or re-enables a
    /// disabled one), which asks the user to allow it: only on a user's
    /// Connect or the first start after sign-in, never at launch.
    public static func load(create: Bool, providerBundleID: String = defaultProviderBundleID,
                            name: String = "Wantastic") async throws -> SystemTunnel? {
        let managers: [NETunnelProviderManager]
        do {
            managers = try await NETunnelProviderManager.loadAllFromPreferences()
        } catch {
            throw ControlError.notInstalled(error.localizedDescription)
        }
        let existing = managers.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerBundleID
        }
        if let existing, !create {
            // A disabled one is enabled again by start().
            return SystemTunnel(manager: existing)
        }
        guard create else { return nil }
        let manager = existing ?? NETunnelProviderManager()
        if existing == nil || !manager.isEnabled {
            let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = providerBundleID
            // Shown in System Settings; the core picks the real server.
            proto.serverAddress = name
            manager.protocolConfiguration = proto
            manager.localizedDescription = name
            manager.isEnabled = true
            do {
                try await manager.saveToPreferences()
                // A saved configuration must be reloaded before it can start.
                try await manager.loadFromPreferences()
            } catch {
                throw ControlError.notInstalled(error.localizedDescription)
            }
        }
        return SystemTunnel(manager: manager)
    }

    public var messaging: any ProviderMessaging {
        SessionMessaging(session: manager.connection as! NETunnelProviderSession)
    }

    /// Re-reads the configuration before starting: the user may have
    /// switched it off (another VPN turned on, or System Settings) or removed
    /// it since launch, and `startVPNTunnel` fails on a disabled or stale one.
    public func start(config: String?) async throws {
        do {
            try await manager.loadFromPreferences()
        } catch {
            throw ControlError.configurationGone
        }
        guard manager.protocolConfiguration != nil else { throw ControlError.configurationGone }
        let restoreOnDemand = UserDefaults.standard.bool(forKey: Self.keepOnDemandKey) && !manager.isOnDemandEnabled
        if !manager.isEnabled || restoreOnDemand {
            manager.isEnabled = true
            if restoreOnDemand {
                // A Connect after a Disconnect brings the always-on rule back.
                manager.onDemandRules = [NEOnDemandRuleConnect()]
                manager.isOnDemandEnabled = true
            }
            do {
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
            } catch {
                throw ControlError.notInstalled(error.localizedDescription)
            }
        }
        do {
            try manager.connection.startVPNTunnel(options: config.map { [Self.configOption: $0 as NSString] })
        } catch let error as NEVPNError
            where error.code == .configurationInvalid || error.code == .configurationStale {
            throw ControlError.configurationGone
        }
    }

    public func stop() {
        // The Mac app's direct flavour keeps an on-demand Connect rule after
        // the move from the daemon (WantasticDirectKit OnDemandPolicy): a
        // Disconnect turns it off first, or the system would reconnect at
        // once. Nothing else sets this key.
        if UserDefaults.standard.bool(forKey: Self.keepOnDemandKey), manager.isOnDemandEnabled {
            manager.isOnDemandEnabled = false
            let manager = self.manager
            Task { @MainActor in
                try? await manager.saveToPreferences()
                manager.connection.stopVPNTunnel()
            }
            return
        }
        manager.connection.stopVPNTunnel()
    }

    /// WantasticDirectKit's OnDemandPolicy.keepOnDemandKey (the same string;
    /// that module is not linked here).
    public static let keepOnDemandKey = "WantasticOnDemand"
}
