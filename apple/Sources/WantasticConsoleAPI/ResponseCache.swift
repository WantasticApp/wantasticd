import CryptoKit
import Foundation
import WantasticKit

/// The last good reply of each read, per account, so screens can show data
/// while offline. Files live in the App Group container under
/// `console-cache/<account>/`, are written atomically and are deleted on
/// sign-out and account deletion. Never the session token.
public final class ResponseCache: Sendable {
    public static let appGroup = AppIdentity.appGroup
    private let root: URL?

    /// root nil: a cache that keeps nothing.
    public init(root: URL?) {
        self.root = root
    }

    /// The App Group container's `console-cache`, nil when the process has
    /// no App Group (then nothing is cached).
    public static func appGroupRoot() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("console-cache", isDirectory: true)
    }

    public func write(_ data: Data, tenant: String, key: String) {
        guard let file = file(tenant: tenant, key: key) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? data.write(to: file, options: [.atomic])
    }

    /// The reply and when it was saved.
    public func read(tenant: String, key: String) -> (data: Data, savedAt: Date)? {
        guard let file = file(tenant: tenant, key: key), let data = try? Data(contentsOf: file) else { return nil }
        let saved = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? Date()
        return (data, saved)
    }

    public func clear(tenant: String) {
        guard let root else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(Self.digest(tenant), isDirectory: true))
    }

    public func clearAll() {
        guard let root else { return }
        try? FileManager.default.removeItem(at: root)
    }

    private func file(tenant: String, key: String) -> URL? {
        guard let root, !tenant.isEmpty else { return nil }
        return root.appendingPathComponent(Self.digest(tenant), isDirectory: true)
            .appendingPathComponent(Self.digest(key) + ".json")
    }

    /// File names never carry account ids or device ids in clear.
    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
