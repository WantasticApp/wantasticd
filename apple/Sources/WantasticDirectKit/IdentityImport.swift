import CryptoKit
import Foundation

/// The copy variant of the identity handover (docs/macos-native-migration.md
/// 2.5), used only if the system extension cannot open the daemon's
/// directory in place (the sandbox file exception refused). It copies the
/// identity files into the extension's own container, atomically and with
/// `config.conf` last, because its presence is what "signed in" means to the
/// core. A container that is already signed in on its own is never
/// overwritten.
public struct IdentityImport: Sendable {
    /// The identity files of the daemon's state directory (section 0).
    public static let files = [
        "accounts", "exitnode.json", "device-claim-key.json", "device-public-key",
        "serial-number", ".device-id", "network-speed.json", "config.conf",
    ]
    public static let markerName = "migrated-from-daemon.json"

    public enum Outcome: Equatable, Sendable {
        case imported
        /// The same manifest was imported before (a repeat is a no-op).
        case alreadyImported
    }

    public enum Failure: Error, Equatable, Sendable {
        /// The container is signed in on its own: reported to the user.
        case alreadySignedIn
        case noSourceConfig
        case invalid(String)
    }

    public let source: URL
    public let container: URL
    /// Validates the staged copy as the core would (state.check).
    public let validate: @Sendable (URL) throws -> Void

    public init(source: URL, container: URL, validate: @escaping @Sendable (URL) throws -> Void) {
        self.source = source
        self.container = container
        self.validate = validate
    }

    struct Marker: Codable, Equatable {
        var manifest: String
        var importedAt: Date
    }

    /// SHA-256 over the source's identity files (names and bytes, sorted).
    public func manifest() throws -> String {
        var hasher = SHA256()
        for (rel, url) in try sourceFiles() {
            hasher.update(data: Data(rel.utf8))
            hasher.update(data: try Data(contentsOf: url))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public func run(now: Date = Date()) throws -> Outcome {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.appendingPathComponent("config.conf").path) else {
            throw Failure.noSourceConfig
        }
        let manifest = try manifest()
        let markerURL = container.appendingPathComponent(Self.markerName)
        let marker = (try? Data(contentsOf: markerURL)).flatMap { try? JSONDecoder().decode(Marker.self, from: $0) }
        if fm.fileExists(atPath: container.appendingPathComponent("config.conf").path) {
            if marker?.manifest == manifest { return .alreadyImported }
            if marker == nil { throw Failure.alreadySignedIn }
        }
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        // A staging left by a crash (no marker written for it): start over.
        for name in (try? fm.contentsOfDirectory(atPath: container.path)) ?? [] where name.hasPrefix(".import-") {
            try? fm.removeItem(at: container.appendingPathComponent(name))
        }
        let staging = container.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }

        for (rel, url) in try sourceFiles() {
            let dest = staging.appendingPathComponent(rel)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let data = try Data(contentsOf: url)
            guard fm.createFile(atPath: dest.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw Failure.invalid("cannot write \(rel)")
            }
            let handle = try FileHandle(forWritingTo: dest)
            try handle.synchronize()
            try handle.close()
        }
        do { try validate(staging) } catch { throw Failure.invalid(String(describing: error)) }

        // Into place, top-level entries, config.conf last.
        let entries = Self.files.filter { fm.fileExists(atPath: staging.appendingPathComponent($0).path) }
        for name in entries {
            let from = staging.appendingPathComponent(name)
            let to = container.appendingPathComponent(name)
            if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
            try fm.moveItem(at: from, to: to)
        }
        let data = try JSONEncoder().encode(Marker(manifest: manifest, importedAt: now))
        try data.write(to: markerURL, options: .atomic)
        return .imported
    }

    /// (relative path, url) of every identity file present in the source.
    func sourceFiles() throws -> [(String, URL)] {
        let fm = FileManager.default
        var out: [(String, URL)] = []
        for name in Self.files {
            let url = source.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                for child in try fm.contentsOfDirectory(atPath: url.path).sorted() {
                    out.append((name + "/" + child, url.appendingPathComponent(child)))
                }
            } else {
                out.append((name, url))
            }
        }
        return out
    }
}
