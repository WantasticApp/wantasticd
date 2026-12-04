import Foundation
import WantasticKit
import NetworkExtension
import os

/// The packet tunnel the extension runs (CONTRACT.md B). A thin shell: the
/// work is in `TunnelSession`, the Go core sits behind `CoreEngine`.
///
/// The overrides are the completion-handler forms, as in WireGuardKit; the
/// async `startTunnel` override needs `nonisolated(nonsending)` to compile
/// under Swift 6 because `options` is not Sendable.
///
/// Outside a running extension `NEPacketTunnelProvider.init` returns nil, so
/// unit tests exercise `TunnelSession` rather than this class.
open class PacketTunnelProvider: NEPacketTunnelProvider, TunnelSettingsApplier, @unchecked Sendable {
    private let session: TunnelSession
    private let logger = Logger(subsystem: AppIdentity.tunnelBundleID, category: "provider")

    /// The system creates the provider with this one.
    public override convenience init() {
        self.init(engine: GoCoreEngine.shared)
    }

    public init(
        engine: any CoreEngine,
        findTunFD: @escaping @Sendable () -> Int32? = { TunnelFileDescriptor.find() },
        pathSource: (any NetworkPathSource)? = SystemNetworkPathSource()
    ) {
        session = TunnelSession(engine: engine, findTunFD: findTunFD, pathSource: pathSource)
        super.init()
    }

    open override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        if let check = TunnelConfiguration.startGuard.withLock({ $0 }), let refusal = check() {
            logger.error("start refused: \(refusal, privacy: .public)")
            return completionHandler(NSError(domain: AppIdentity.tunnelBundleID, code: 1,
                                             userInfo: [NSLocalizedDescriptionKey: refusal]))
        }
        let done = Reply(completionHandler)
        let config = TunnelConfiguration.config(options: options)
        let stateDir: URL
        do {
            stateDir = try TunnelConfiguration.stateDirectory()
        } catch {
            logger.error("start failed: \(String(describing: error), privacy: .public)")
            return completionHandler(error)
        }
        Task {
            do {
                try await session.start(config: config, stateDir: stateDir.path, applier: self)
                done.call(nil)
            } catch {
                logger.error("start failed: \(String(describing: error), privacy: .public)")
                done.call(error)
            }
        }
    }

    open override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        logger.info("stopping, reason \(reason.rawValue)")
        let done = Reply(completionHandler)
        Task {
            await session.stop()
            done.call()
        }
    }

    open override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let done = Reply(completionHandler)
        Task {
            let reply = await session.request(messageData)
            done.call?(reply)
        }
    }

    public func apply(_ settings: NetworkSettings) async throws {
        let mapped = try NetworkSettingsMapper.map(settings)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            setTunnelNetworkSettings(mapped) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}

/// Carries a system completion handler into a Task, where it is called
/// exactly once.
private struct Reply<Handler>: @unchecked Sendable {
    let call: Handler
    init(_ handler: Handler) { call = handler }
}
