import Foundation
import os
import WantasticCoreC

/// The Go core in libwantastic.a, through the C functions of CONTRACT.md A.2.
///
/// The core is one per process, so is this: use `shared`. The archive is
/// linked by the extension bundle; unit tests never call this type and their
/// bundle defines stand-in symbols so it still links.
public final class GoCoreEngine: CoreEngine {
    public static let shared = GoCoreEngine()

    private init() {}

    public func start(config: String, tunFD: Int32, stateDir: String) throws {
        if let reply = takeString(wt_start(config, tunFD, stateDir)) {
            throw CoreEngineError.startFailed(Self.errorMessage(reply))
        }
    }

    public func stop() {
        wt_stop()
    }

    public func request(_ json: String) -> String? {
        takeString(wt_request(json))
    }

    public func networkSettings() -> String? {
        takeString(wt_network_settings())
    }

    public func setEventHandler(_ handler: (@Sendable (CoreEvent) -> Void)?) {
        // The C callback cannot capture anything, so it reads the handler
        // from a static. It stays registered; a nil handler drops events.
        EventRelay.handler.withLock { $0 = handler }
        EventRelay.registerOnce
    }

    /// Copies a string the core returned and frees it with `wt_free`.
    private func takeString(_ p: UnsafeMutablePointer<CChar>?) -> String? {
        guard let p else { return nil }
        defer { wt_free(p) }
        return String(cString: p)
    }

    /// `wt_start` returns error JSON (`{"error": "..."}`); fall back to the
    /// raw text if it is anything else.
    static func errorMessage(_ reply: String) -> String {
        if let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
           let message = object["error"] as? String, !message.isEmpty {
            return message
        }
        return reply
    }
}

private enum EventRelay {
    static let handler = OSAllocatedUnfairLock<(@Sendable (CoreEvent) -> Void)?>(initialState: nil)

    /// Registers the C callback the first time it is read.
    static let registerOnce: Void = {
        wt_set_event_callback { kind in
            guard let kind, let event = CoreEvent(rawValue: String(cString: kind)) else { return }
            EventRelay.handler.withLock { $0 }?(event)
        }
    }()
}
