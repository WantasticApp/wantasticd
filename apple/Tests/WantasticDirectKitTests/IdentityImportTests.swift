import Foundation
import Testing
@testable import WantasticDirectKit

@Suite struct IdentityImportTests {
    let fm = FileManager.default

    func tempDir() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("wt-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func daemonDir() throws -> URL {
        let src = try tempDir()
        try Data(#"{"private_key":"k"}"#.utf8).write(to: src.appendingPathComponent("config.conf"))
        try Data("raw-machine-id\n".utf8).write(to: src.appendingPathComponent(".device-id"))
        try Data("{}".utf8).write(to: src.appendingPathComponent("exitnode.json"))
        try fm.createDirectory(at: src.appendingPathComponent("accounts"), withIntermediateDirectories: true)
        try Data(#"{"accounts":[]}"#.utf8).write(to: src.appendingPathComponent("accounts/index.json"))
        try Data("logs".utf8).write(to: src.appendingPathComponent("wantasticd.log")) // not identity
        return src
    }

    @Test func importsWithConfigLastAndIsIdempotent() throws {
        let src = try daemonDir(), dst = try tempDir()
        defer { try? fm.removeItem(at: src); try? fm.removeItem(at: dst) }
        let imp = IdentityImport(source: src, container: dst, validate: { staged in
            // The staged copy is complete before anything moves into place.
            #expect(FileManager.default.fileExists(atPath: staged.appendingPathComponent("config.conf").path))
        })
        #expect(try imp.run() == .imported)
        for name in ["config.conf", ".device-id", "exitnode.json", "accounts/index.json", IdentityImport.markerName] {
            #expect(fm.fileExists(atPath: dst.appendingPathComponent(name).path), "\(name)")
        }
        #expect(!fm.fileExists(atPath: dst.appendingPathComponent("wantasticd.log").path))
        let mode = try fm.attributesOfItem(atPath: dst.appendingPathComponent("config.conf").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try imp.run() == .alreadyImported)
        // The originals stay (rollback before done).
        #expect(fm.fileExists(atPath: src.appendingPathComponent("config.conf").path))
        #expect(IdentityImport.files.last == "config.conf")
    }

    @Test func neverOverwritesASignedInContainer() throws {
        let src = try daemonDir(), dst = try tempDir()
        defer { try? fm.removeItem(at: src); try? fm.removeItem(at: dst) }
        try Data("mine".utf8).write(to: dst.appendingPathComponent("config.conf"))
        let imp = IdentityImport(source: src, container: dst, validate: { _ in })
        #expect(throws: IdentityImport.Failure.alreadySignedIn) { try imp.run() }
        #expect(try String(contentsOf: dst.appendingPathComponent("config.conf"), encoding: .utf8) == "mine")
    }

    @Test func invalidStateChangesNothing() throws {
        let src = try daemonDir(), dst = try tempDir()
        defer { try? fm.removeItem(at: src); try? fm.removeItem(at: dst) }
        struct Bad: Error {}
        let imp = IdentityImport(source: src, container: dst, validate: { _ in throw Bad() })
        #expect(throws: IdentityImport.Failure.self) { try imp.run() }
        #expect(try fm.contentsOfDirectory(atPath: dst.path).isEmpty)
    }

    @Test func leftoverStagingIsRedone() throws {
        let src = try daemonDir(), dst = try tempDir()
        defer { try? fm.removeItem(at: src); try? fm.removeItem(at: dst) }
        let crash = dst.appendingPathComponent(".import-crashed")
        try fm.createDirectory(at: crash, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: crash.appendingPathComponent("config.conf"))
        #expect(try IdentityImport(source: src, container: dst, validate: { _ in }).run() == .imported)
        #expect(!fm.fileExists(atPath: crash.path))
    }

    @Test func noSourceConfig() throws {
        let src = try tempDir(), dst = try tempDir()
        defer { try? fm.removeItem(at: src); try? fm.removeItem(at: dst) }
        #expect(throws: IdentityImport.Failure.noSourceConfig) {
            try IdentityImport(source: src, container: dst, validate: { _ in }).run()
        }
    }
}
