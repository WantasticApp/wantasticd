import Foundation
import Testing
@testable import WantasticTunnel

/// The iOS state directory (device key, WireGuard key, logs) is excluded from
/// backups so a restore cannot clone the device identity. The flag sits on
/// the directory: files the core rewrites atomically stay covered.
@Suite struct StateDirectoryBackupTests {
    @Test func directoryIsFlaggedAndFilesWrittenLaterStayInside() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wt-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(TunnelConfiguration.excludeFromBackup(dir))
        let fresh = URL(fileURLWithPath: dir.path, isDirectory: true) // no cached resource values
        #expect(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        // An atomic rewrite (as the core saves config.conf) keeps the file
        // under the flagged directory.
        let file = dir.appendingPathComponent("config.conf")
        try Data("a".utf8).write(to: file, options: .atomic)
        try Data("b".utf8).write(to: file, options: .atomic)
        #expect(try URL(fileURLWithPath: dir.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
            .isExcludedFromBackup == true)

        // Idempotent.
        #expect(TunnelConfiguration.excludeFromBackup(dir))
    }

    @Test func missingDirectoryReportsFailure() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("wt-missing-\(UUID().uuidString)")
        #expect(!TunnelConfiguration.excludeFromBackup(missing))
    }
}
