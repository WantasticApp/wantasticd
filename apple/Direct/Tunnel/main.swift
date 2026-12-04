import Foundation
import NetworkExtension
import os
import WantasticDirectKit
import WantasticTunnel

// The direct (Developer ID) flavour's packet tunnel: a system extension
// (docs/macos-native-migration.md 1.1 and 1.3). The system starts it as
// root, like a launchd daemon, and it stays up across logout. The provider
// class is the same PacketTunnel as the App Store appex
// (TunnelExtension/PacketTunnel.swift); only the packaging and the state
// directory differ.

private let logger = Logger(subsystem: DirectFlavour.tunnelBundleID, category: "main")

// The state directory is the daemon's own (1.4, preferred variant): after a
// migration the core opens the files the daemon used, so the device keeps
// its identity without a copy. A fresh install creates it.
do {
    try FileManager.default.createDirectory(at: DirectFlavour.stateDirectory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
} catch {
    logger.error("state directory: \(String(describing: error), privacy: .public)")
}
TunnelConfiguration.stateDirectoryOverride.withLock { $0 = DirectFlavour.stateDirectory }
// One key, one live tunnel: the tunnel starts only when the daemon's
// migration state hands this Mac over, or no daemon is installed; anything
// unreadable or uncheckable refuses (WantasticDirectKit ExtensionStartGuard).
TunnelConfiguration.startGuard.withLock {
    $0 = {
        let stateFile = DirectFlavour.stateDirectory.appendingPathComponent("migration/state.json")
        return ExtensionStartGuard.check(stateFile: stateFile)
    }
}

autoreleasepool {
    NEProvider.startSystemExtensionMode()
}

// The XPC service the app talks to while no tunnel runs (sign-in, status,
// the migration check).
let xpcListener = TunnelXPCListener(stateDirectory: DirectFlavour.stateDirectory)
xpcListener.start()

dispatchMain()
