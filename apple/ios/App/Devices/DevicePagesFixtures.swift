// The device pages' UI fixtures on iOS (Debug only): the one-shot check,
// traceroute and SSH answer from here, so the UI tests never send a packet
// to a 10.255.x address (which the Mac running the simulator may route
// through a real tunnel). The stored snapshots are in
// Support/DeviceFixtures.swift (shared with the Mac window).
//
//   -UITestSSHHost host:port   the real swift-nio-ssh stack against a local
//                              sshd instead of the scripted shell.
#if DEBUG
import Foundation
import WantasticDevicePages
import WantasticTerminal

enum DevicePagesFixtures {
    /// The check finds SSH on home-router and nothing elsewhere.
    static let probe: ReachabilityCheck.Probe = { host, port, _ in
        try? await Task.sleep(for: .milliseconds(400))
        return host == "10.255.0.4" && port == 22
    }

    /// Through the tunnel: the hub, then the device. The internet path:
    /// eight hops with one silent router.
    static func traceroute(to address: String) -> AsyncThrowingStream<TraceHop, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let overlay = address.hasPrefix("10.255.")
                let path: [String?] = overlay
                    ? ["10.255.0.1", address]
                    : ["192.168.1.1", "100.64.0.1", "203.0.113.65", nil, "198.51.100.129", "198.51.100.14", "198.51.100.2", address]
                for (i, hop) in path.enumerated() {
                    try? await Task.sleep(for: .milliseconds(250))
                    if Task.isCancelled { break }
                    let base = Double(4 + i * 6)
                    let rtts: [Double?] = hop == nil ? [nil, nil, nil] : [base + 0.4, base + 1.1, base + 0.7]
                    continuation.yield(TraceHop(ttl: i + 1, address: hop, rtts: rtts, reachedTarget: hop == address))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `-UITestSSHHost 127.0.0.1:2222`: the same user and credentials, sent
    /// to a local sshd with the real stack.
    static func realSSHOverride(_ config: SSHSession.Config) -> SSHSession.Config? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-UITestSSHHost"), i + 1 < args.count else { return nil }
        let parts = args[i + 1].split(separator: ":")
        guard parts.count == 2, let port = Int(parts[1]) else { return nil }
        var real = config
        real.host = String(parts[0])
        real.port = port
        return real
    }
}

/// A scripted shell: the host-key question, a banner, a prompt, an echo
/// with line editing, and a few commands. "wrong" as the password fails.
final class FixtureSSHSession: SSHShellSession, @unchecked Sendable {
    var checkHostKey: (@Sendable (_ algorithm: String, _ fingerprint: String) async -> HostKeyDecision)?
    var onOutput: (@Sendable ([UInt8]) -> Void)?
    var onClose: (@Sendable (SSHSessionError?) -> Void)?
    private(set) var hostFingerprint: String?
    private(set) var hostAlgorithm: String?

    private let config: SSHSession.Config
    private let lock = NSLock()
    private var line = ""
    private var open = false

    init(config: SSHSession.Config) {
        self.config = config
    }

    private var prompt: String { "\u{1B}[32m\(config.user)@fixture\u{1B}[0m:\u{1B}[34m~\u{1B}[0m$ " }

    func start() async throws {
        try await Task.sleep(for: .milliseconds(300))
        let algorithm = "ssh-ed25519"
        let fingerprint = "SHA256:3fQk1xV0sP9mR2bY7cZt4uW8eH6jN5aLdG0oKq1iXyE"
        hostAlgorithm = algorithm
        hostFingerprint = fingerprint
        let decision = await checkHostKey?(algorithm, fingerprint) ?? .reject
        switch decision {
        case .trust: break
        case .reject: throw SSHSessionError.hostKeyRejected
        case .changed(let saved): throw SSHSessionError.hostKeyChanged(saved: saved, presented: fingerprint)
        }
        try await Task.sleep(for: .milliseconds(200))
        if config.password == "wrong" { throw SSHSessionError.authenticationFailed }
        lock.withLock { open = true }
        emit("Welcome to fixture (GNU/Linux 6.8.0 x86_64)\r\n\r\nLast login: Fri Dec  5 09:12:44 2026 from 10.255.0.1\r\n"
             + prompt)
    }

    func write(_ bytes: [UInt8]) {
        guard lock.withLock({ open }) else { return }
        var out = ""
        for b in bytes {
            switch b {
            case 0x0D, 0x0A:
                let command = lock.withLock { () -> String in
                    let c = line
                    line = ""
                    return c
                }
                out += "\r\n" + run(command.trimmingCharacters(in: .whitespaces))
                if command.trimmingCharacters(in: .whitespaces) == "exit" {
                    emit(out)
                    close()
                    return
                }
                out += prompt
            case 0x7F, 0x08:
                let removed = lock.withLock { () -> Bool in
                    guard !line.isEmpty else { return false }
                    line.removeLast()
                    return true
                }
                if removed { out += "\u{08} \u{08}" }
            case 0x03:
                lock.withLock { line = "" }
                out += "^C\r\n" + prompt
            case 0x1B:
                break
            default:
                if b >= 0x20, b < 0x7F {
                    let c = Character(UnicodeScalar(b))
                    lock.withLock { line.append(c) }
                    out.append(c)
                }
            }
        }
        if !out.isEmpty { emit(out) }
    }

    private func run(_ command: String) -> String {
        switch command {
        case "": return ""
        case "uname -a": return "Linux fixture 6.8.0-49-generic #49-Ubuntu SMP x86_64 GNU/Linux\r\n"
        case "uptime": return " 09:14:02 up 45 days,  3:01,  1 user,  load average: 0.08, 0.11, 0.09\r\n"
        case "whoami": return config.user + "\r\n"
        case "exit": return "logout\r\n"
        case "ls": return "\u{1B}[34mbackups\u{1B}[0m  notes.txt  \u{1B}[34mscripts\u{1B}[0m\r\n"
        default: return "\(command.split(separator: " ").first ?? ""): command not found\r\n"
        }
    }

    private func emit(_ text: String) {
        onOutput?(Array(text.utf8))
    }

    func resize(columns: Int, rows: Int) {}

    func close() {
        let was = lock.withLock { () -> Bool in
            let w = open
            open = false
            return w
        }
        if was { onClose?(nil) }
    }
}
#endif
