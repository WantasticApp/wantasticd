import Foundation
import Testing
@testable import WantasticTerminal
import WantasticDevicePages

// The iOS accessory key row and the terminal model's iOS behaviour.

@Test func accessoryRowOrderAndBytes() {
    #expect(TerminalKeys.accessoryRow == [.esc, .ctrl, .tab, .up, .down, .left, .right, .pipe, .tilde, .slash, .dash, .paste])
    #expect(TerminalKeys.bytes(.esc, applicationCursor: false) == [0x1B])
    #expect(TerminalKeys.bytes(.tab, applicationCursor: false) == [0x09])
    #expect(TerminalKeys.bytes(.up, applicationCursor: false) == [0x1B, 0x5B, 0x41])
    #expect(TerminalKeys.bytes(.up, applicationCursor: true) == [0x1B, 0x4F, 0x41])
    #expect(TerminalKeys.bytes(.left, applicationCursor: true) == [0x1B, 0x4F, 0x44])
    #expect(TerminalKeys.bytes(.pipe, applicationCursor: false) == Array("|".utf8))
    #expect(TerminalKeys.bytes(.ctrl, applicationCursor: false) == nil)
    #expect(TerminalKeys.bytes(.paste, applicationCursor: false) == nil)
    // Ctrl + a key on the row.
    #expect(TerminalKeys.bytes(.dash, applicationCursor: false, control: true) == [0x1F])
}

@Test func controlCharacters() {
    #expect(TerminalKeys.control("c") == 0x03)
    #expect(TerminalKeys.control("C") == 0x03)
    #expect(TerminalKeys.control("[") == 0x1B)
    #expect(TerminalKeys.control("@") == 0x00)
    #expect(TerminalKeys.control("?") == 0x7F)
    #expect(TerminalKeys.control("1") == nil)
}

@Test func pasteAsksOverFiveLinesAndFontSteps() {
    #expect(TerminalKeys.pasteNeedsConfirmation("a\nb\nc\nd\ne") == nil)
    #expect(TerminalKeys.pasteNeedsConfirmation("a\nb\nc\nd\ne\nf") == 6)
    #expect(TerminalKeys.fontSize(12, step: 1) == 13)
    #expect(TerminalKeys.fontSize(24, step: 1) == 24)
    #expect(TerminalKeys.fontSize(9, step: -1) == 9)
    #expect(TerminalKeys.fontSize(18, step: 0) == 13)
}

/// A shell that connects at once and records what it gets.
private final class FakeShell: SSHShellSession, @unchecked Sendable {
    var checkHostKey: (@Sendable (String, String) async -> HostKeyDecision)?
    var onOutput: (@Sendable ([UInt8]) -> Void)?
    var onClose: (@Sendable (SSHSessionError?) -> Void)?
    var hostFingerprint: String? = "SHA256:fake"
    var hostAlgorithm: String? = "ssh-ed25519"
    private(set) var closed = false
    private(set) var written: [UInt8] = []

    func start() async throws {
        _ = await checkHostKey?("ssh-ed25519", "SHA256:fake")
        onOutput?(Array("hello".utf8))
    }
    func write(_ bytes: [UInt8]) { written += bytes }
    func resize(columns: Int, rows: Int) {}
    func close() { closed = true }
}

@MainActor
@Test func outputBeforeTheViewIsKeptAndBackgroundEndsTheSession() async throws {
    let known = KnownHostsStore(file: nil)
    known.trust(deviceID: "d1", port: 22, displayName: "x", algorithm: "ssh-ed25519", fingerprint: "SHA256:fake")
    let model = TerminalSessionModel(target: SSHTarget(deviceID: "d1", deviceName: "box", address: "10.0.0.2", user: "admin"),
                                     knownHosts: known, secrets: MemorySSHSecretStore(), strings: .english)
    let shell = FakeShell()
    model.makeSession = { _ in shell }
    model.connect(SSHCredentials(password: "pw"))
    for _ in 0..<100 where !model.isConnected { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.isConnected)
    try await Task.sleep(for: .milliseconds(50))
    // The view attaches late: it still gets "Connecting…" and the banner.
    var received: [UInt8] = []
    model.onOutput = { received += $0 }
    let text = String(decoding: received, as: UTF8.self)
    #expect(text.contains("Connecting to admin@10.0.0.2"))
    #expect(text.contains("hello"))

    model.appMovedToBackground()
    #expect(model.state == .closed)
    #expect(model.endedInBackground)
    #expect(shell.closed)
    #expect(String(decoding: received, as: UTF8.self).contains("Session ended while Wantastic was in the background."))
    // Reconnect starts a new session (never silently).
    let second = FakeShell()
    model.makeSession = { _ in second }
    model.reconnect()
    #expect(!model.endedInBackground)
    for _ in 0..<100 where !model.isConnected { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.isConnected)
}
