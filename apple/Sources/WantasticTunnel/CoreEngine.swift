import Foundation

/// What the core reports through its event callback.
public enum CoreEvent: String, Sendable {
    /// `networkSettings()` changed; the provider re-applies it.
    case settings
    /// The tunnel state changed (connected, disconnected, ...).
    case state
}

public enum CoreEngineError: Error, Equatable, Sendable {
    /// `wt_start` refused; the message comes from the core.
    case startFailed(String)
}

/// The Go core as the provider sees it. `GoCoreEngine` calls libwantastic;
/// tests use a fake. Calls may block (a `ping` request waits for replies),
/// so callers run them off the cooperative pool.
public protocol CoreEngine: AnyObject, Sendable {
    /// Starts the engine with the account config on an open utun fd; an
    /// empty config means the `config.conf` the core keeps in `stateDir`,
    /// the App Group directory for keys, accounts and caches.
    func start(config: String, tunFD: Int32, stateDir: String) throws
    func stop()
    /// One request/response in the JSON of CONTRACT.md A.6. nil when the
    /// core gave no reply.
    func request(_ json: String) -> String?
    /// The current settings JSON (CONTRACT.md A.5), nil when not available.
    func networkSettings() -> String?
    /// Receives core events, possibly on a core thread; nil stops delivery.
    /// The handler must return quickly.
    func setEventHandler(_ handler: (@Sendable (CoreEvent) -> Void)?)
}
