import Foundation
import os
import SystemExtensions
import WantasticDirectKit

/// Activates the bundled system extension (docs/macos-native-migration.md
/// 2.4 step 3.1 and 3.4). Submitted on every launch: it is idempotent, and
/// it is how an updated app replaces the running extension.
@MainActor
final class SystemExtensionActivator: NSObject, OSSystemExtensionRequestDelegate {
    private let logger = Logger(subsystem: DirectFlavour.appBundleID, category: "sysex")
    private var waiting: CheckedContinuation<ActivationResult, Error>?
    /// Called when an approval given later in System Settings completes the
    /// request.
    var onActivated: (() -> Void)?

    func activate() async throws -> ActivationResult {
        if let pending = waiting {
            waiting = nil
            pending.resume(throwing: DirectError("superseded"))
        }
        return try await withCheckedThrowingContinuation { cont in
            waiting = cont
            let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: DirectFlavour.tunnelBundleID,
                                                                     queue: .main)
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    private func finish(_ result: Result<ActivationResult, Error>) {
        guard let cont = waiting else {
            if case .success(.activated) = result { onActivated?() }
            return
        }
        waiting = nil
        cont.resume(with: result)
    }

    nonisolated func request(_ request: OSSystemExtensionRequest,
                             actionForReplacingExtension existing: OSSystemExtensionProperties,
                             withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        switch ExtensionReplacement.decide(installedShort: existing.bundleShortVersion, installedBuild: existing.bundleVersion,
                                           bundledShort: ext.bundleShortVersion, bundledBuild: ext.bundleVersion) {
        case .replace: return .replace
        case .cancel: return .cancel
        }
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        MainActor.assumeIsolated {
            logger.info("system extension needs approval in System Settings")
            // The request stays pending; didFinishWithResult follows the
            // approval. The flow reports "needs approval" now.
            if let cont = waiting {
                waiting = nil
                cont.resume(returning: .needsApproval)
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        MainActor.assumeIsolated {
            switch result {
            case .completed: finish(.success(.activated))
            case .willCompleteAfterReboot: finish(.success(.willCompleteAfterReboot))
            @unknown default: finish(.success(.activated))
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            let nsError = error as NSError
            // Cancelled by our own replacement answer: the same version is
            // already active.
            if nsError.domain == OSSystemExtensionErrorDomain,
               nsError.code == OSSystemExtensionError.requestCanceled.rawValue {
                finish(.success(.activated))
                return
            }
            logger.error("activation failed: \(error.localizedDescription, privacy: .public)")
            finish(.failure(error))
        }
    }
}
