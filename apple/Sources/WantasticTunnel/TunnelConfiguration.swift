import Foundation

/// Where the extension finds the account config and its state directory.
public enum TunnelConfiguration {
    /// Placeholder until the team ID exists (CONTRACT.md).
    public static let appGroup = "group.app.wantastic.mac"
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
    public static func stateDirectory(appGroup: String = appGroup) throws -> URL {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            throw Failure.noAppGroup(appGroup)
        }
        return url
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
