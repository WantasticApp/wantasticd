import Foundation
import os
import WantasticKit

/// Where the extension finds the account config and its state directory.
public enum TunnelConfiguration {
    /// Placeholder until the team ID exists (CONTRACT.md).
    public static let appGroup = AppIdentity.appGroup
    /// The `startTunnel` option carrying the config JSON (String or Data).
    public static let configOption = "config"

    public enum Failure: Error, Equatable, Sendable {
        /// The App Group container is not available (entitlement missing).
        case noAppGroup(String)
        /// No utun fd was found after applying placeholder settings.
        case noTunnelFD
        /// `start` was called while the session was starting or running.
        case alreadyRunning
    }

    /// The App Group container, the core's state directory.
    ///
    /// On iOS the container is excluded from iCloud and computer backups: it
    /// holds the device key (`device-claim-key.json`), the WireGuard key
    /// (`config.conf`) and the core's logs, and a restore onto a second
    /// iPhone would clone the device identity. The flag sits on the directory
    /// because the core rewrites its files atomically, which drops per-file
    /// flags. File protection stays the default (until first unlock), so
    /// on-demand and boot starts still read the config.
    public static func stateDirectory(appGroup: String = appGroup) throws -> URL {
        if let url = stateDirectoryOverride.withLock({ $0 }) {
            return url
        }
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            throw Failure.noAppGroup(appGroup)
        }
        #if os(iOS)
        excludeFromBackup(url)
        #endif
        return url
    }

    /// Replaces the App Group container as the state directory when set.
    /// Only the Mac's direct-flavour system extension sets it, once at start
    /// (Direct/Tunnel/main.swift): it runs as root, where an App Group
    /// container is not shared with the app, and keeps its state in the
    /// daemon's directory (docs/macos-native-migration.md 1.4). nil, the
    /// default everywhere else, keeps the App Group container.
    public static let stateDirectoryOverride = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// Asked before every tunnel start when set: a non-nil answer refuses
    /// the start with that text. Only the Mac's direct-flavour system
    /// extension sets it (Direct/Tunnel/main.swift: the daemon may still own
    /// the device key). nil, the default everywhere else, never refuses.
    public static let startGuard = OSAllocatedUnfairLock<(@Sendable () -> String?)?>(initialState: nil)

    /// Marks a directory (and so everything in it) as not backed up. Best
    /// effort: a failure leaves the directory usable, and the next call tries
    /// again.
    @discardableResult
    public static func excludeFromBackup(_ url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true {
            return true
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        return (try? target.setResourceValues(values)) != nil
    }

    /// The config the app passed in the start options, else "". With "" the
    /// core uses the `config.conf` it keeps in the state directory (current
    /// after account switches and settings changes) and reports it missing;
    /// on-demand and system starts pass no options.
    public static func config(options: [String: NSObject]?) -> String {
        switch options?[configOption] {
        case let text as NSString:
            return text as String
        case let data as NSData:
            return String(data: data as Data, encoding: .utf8) ?? ""
        default:
            return ""
        }
    }
}
