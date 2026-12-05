import CryptoKit
import Foundation
import Observation
import Security
import WantasticDevicePages

/// Who and where a terminal connects to.
public struct SSHTarget: Sendable, Equatable, Hashable {
    /// A stable id of the device (console peer id or public key): the
    /// known-hosts and Keychain key.
    public var deviceID: String
    public var deviceName: String
    public var address: String
    public var port: Int
    public var user: String

    public init(deviceID: String, deviceName: String, address: String, port: Int = 22, user: String) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.address = LaunchTargets.bareAddress(address)
        self.port = port
        self.user = user
    }

    /// "admin@office-gw".
    public var title: String { user.isEmpty ? deviceName : "\(user)@\(deviceName)" }
}

/// How the user signs in for one session.
public struct SSHCredentials: Sendable {
    public var password: String?
    public var useKey: Bool
    public var savePassword: Bool

    public init(password: String? = nil, useKey: Bool = false, savePassword: Bool = false) {
        self.password = password
        self.useKey = useKey
        self.savePassword = savePassword
    }
}

/// The first-use host key question (section 7.2).
public struct HostKeyPrompt: Sendable, Equatable {
    public var algorithm: String
    public var fingerprint: String
}

/// One terminal session's state for its window (section 7.3). The app never
/// reconnects silently: a closed session shows Reconnect.
@MainActor
@Observable
public final class TerminalSessionModel: Identifiable {
    public enum State: Equatable {
        case idle
        case connecting
        case awaitingHostKey(HostKeyPrompt)
        case connected
        case closed
        case failed(SSHSessionError)
    }

    public nonisolated let id = UUID()
    public private(set) var target: SSHTarget
    public private(set) var state: State = .idle
    public private(set) var fingerprint: String?
    public private(set) var algorithm: String?
    /// The path word for the status bar (Direct / Relay), set by the app.
    public var pathWord: String?

    /// The terminal view's sink for output (set by the view). Output that
    /// arrives before a view is attached is kept and handed over then.
    @ObservationIgnored public var onOutput: (([UInt8]) -> Void)? {
        didSet {
            guard let onOutput, !pendingOutput.isEmpty else { return }
            let bytes = pendingOutput
            pendingOutput = []
            onOutput(bytes)
        }
    }
    @ObservationIgnored private var pendingOutput: [UInt8] = []
    /// iOS: the session ended because the app went to the background.
    public private(set) var endedInBackground = false
    @ObservationIgnored private var session: (any SSHShellSession)?
    @ObservationIgnored private var hostKeyContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var credentials = SSHCredentials()
    @ObservationIgnored private var size = (columns: 80, rows: 24)
    @ObservationIgnored private let knownHosts: KnownHostsStore
    @ObservationIgnored private let secrets: any SSHSecretStore
    @ObservationIgnored private let strings: DeviceStrings
    /// Test hook: makes the session (the real one by default).
    @ObservationIgnored public var makeSession: (SSHSession.Config) -> any SSHShellSession = { SSHSession(config: $0) }

    public init(target: SSHTarget, knownHosts: KnownHostsStore, secrets: any SSHSecretStore, strings: DeviceStrings) {
        self.target = target
        self.knownHosts = knownHosts
        self.secrets = secrets
        self.strings = strings
    }

    public var isConnected: Bool { state == .connected }
    public var isBusy: Bool {
        switch state {
        case .connecting, .awaitingHostKey: return true
        default: return false
        }
    }

    /// Connects with these credentials (kept for Reconnect and ⌘T, in
    /// memory only).
    public func connect(_ credentials: SSHCredentials) {
        self.credentials = credentials
        start()
    }

    /// The user typed in the connect form.
    public func setUser(_ user: String) {
        target.user = user
    }

    /// Back to the connect form (after a refused password).
    public func resetToIdle() {
        session?.close()
        session = nil
        state = .idle
    }

    /// Reconnect: the same credentials, a new session.
    public func reconnect() {
        guard !isBusy, state != .connected else { return }
        start()
    }

    private func start() {
        session?.close()
        endedInBackground = false
        state = .connecting
        let key = credentials.useKey ? secrets.privateKey() : nil
        let password = credentials.password ?? (credentials.useKey ? nil : secrets.password(deviceID: target.deviceID, user: target.user))
        let config = SSHSession.Config(host: target.address, port: target.port, user: target.user, password: password,
                                       privateKey: key, columns: size.columns, rows: size.rows)
        let session = makeSession(config)
        self.session = session
        let target = self.target
        let knownHosts = self.knownHosts
        session.checkHostKey = { [weak self] algorithm, fingerprint in
            switch knownHosts.verdict(deviceID: target.deviceID, port: target.port, fingerprint: fingerprint) {
            case .match:
                return .trust
            case .mismatch(let saved):
                return .changed(saved: saved.fingerprint)
            case .unknown:
                let trusted = await self?.askHostKey(algorithm: algorithm, fingerprint: fingerprint) ?? false
                if trusted {
                    knownHosts.trust(deviceID: target.deviceID, port: target.port, displayName: target.title,
                                     algorithm: algorithm, fingerprint: fingerprint)
                    return .trust
                }
                return .reject
            }
        }
        session.onOutput = { [weak self] bytes in
            Task { @MainActor in self?.deliver(bytes) }
        }
        session.onClose = { [weak self] error in
            Task { @MainActor in self?.ended(error, session: session) }
        }
        feedLine(strings("term.connecting", ["target": "\(target.user)@\(target.address)"]))
        Task { [weak self] in
            do {
                try await session.start()
                guard let self, self.session === session else { return }
                self.state = .connected
                self.fingerprint = session.hostFingerprint
                self.algorithm = session.hostAlgorithm
                if self.credentials.savePassword, let password = self.credentials.password, !self.credentials.useKey {
                    if !self.secrets.setPassword(password, deviceID: target.deviceID, user: target.user) {
                        // Say so: the next connection will ask again.
                        self.feedLine(self.strings("term.saveFailed"))
                    }
                }
            } catch {
                guard let self, self.session === session else { return }
                let e = error as? SSHSessionError ?? .unreachable(String(describing: error))
                self.state = .failed(e)
                self.fingerprint = session.hostFingerprint
            }
        }
    }

    private func askHostKey(algorithm: String, fingerprint: String) async -> Bool {
        await withCheckedContinuation { continuation in
            hostKeyContinuation?.resume(returning: false)
            hostKeyContinuation = continuation
            state = .awaitingHostKey(HostKeyPrompt(algorithm: algorithm, fingerprint: fingerprint))
        }
    }

    /// The TOFU sheet's answer.
    public func answerHostKey(trust: Bool) {
        let continuation = hostKeyContinuation
        hostKeyContinuation = nil
        if trust { state = .connecting }
        continuation?.resume(returning: trust)
    }

    /// Removes the saved key after a mismatch (behind a second confirmation in the UI).
    public func removeSavedHostKey() {
        knownHosts.remove(host: KnownHostsStore.hostKey(deviceID: target.deviceID, port: target.port))
    }

    private func ended(_ error: SSHSessionError?, session: any SSHShellSession) {
        guard self.session === session else { return }
        if state == .connected {
            feedLine(strings("term.closed"))
            state = .closed
        } else if case .failed = state {
            // Already shown.
        } else if let error {
            state = .failed(error)
        } else {
            state = .closed
        }
    }

    /// The VPN went down: sessions end with a line saying so.
    public func vpnDisconnected() {
        guard state == .connected || isBusy else { return }
        feedLine(strings("term.vpnDown"))
        session?.close()
        state = .closed
    }

    /// iOS: the app went to the background, where the system suspends the
    /// socket. The session ends with a line saying so; Reconnect starts a
    /// new one (never silently).
    public func appMovedToBackground() {
        guard state == .connected || isBusy else { return }
        hostKeyContinuation?.resume(returning: false)
        hostKeyContinuation = nil
        feedLine(strings("term.backgroundEnded"))
        let old = session
        session = nil
        old?.close()
        state = .closed
        endedInBackground = true
    }

    public func send(_ bytes: [UInt8]) {
        guard state == .connected else { return }
        session?.write(bytes)
    }

    public func resize(columns: Int, rows: Int) {
        size = (columns, rows)
        session?.resize(columns: columns, rows: rows)
    }

    public func close() {
        hostKeyContinuation?.resume(returning: false)
        hostKeyContinuation = nil
        session?.close()
        session = nil
        if state != .idle { state = .closed }
    }

    /// A line of the app's own in the terminal (dimmed).
    private func feedLine(_ text: String) {
        deliver(Array(("\r\n\u{1B}[2m" + text + "\u{1B}[0m\r\n").utf8))
    }

    private func deliver(_ bytes: [UInt8]) {
        if let onOutput {
            onOutput(bytes)
        } else {
            // Kept for the view; capped so a detached session can't grow it.
            pendingOutput.append(contentsOf: bytes)
            if pendingOutput.count > 256 * 1024 { pendingOutput.removeFirst(pendingOutput.count - 256 * 1024) }
        }
    }

    /// The status bar text: "Connected · 10.255.0.20:22 · Direct · ed25519 SHA256:3f…".
    public var statusLine: String {
        let stateWord: String
        switch state {
        case .connected: stateWord = strings("term.connected")
        case .connecting, .awaitingHostKey: stateWord = strings("term.connecting", ["target": target.address])
        default: stateWord = strings("term.disconnected")
        }
        var parts = [stateWord, "\(target.address):\(target.port)"]
        if let pathWord { parts.append(pathWord) }
        if let fingerprint {
            let short = fingerprint.count > 18 ? String(fingerprint.prefix(18)) + "…" : fingerprint
            parts.append([algorithm?.replacingOccurrences(of: "ssh-", with: ""), short].compactMap { $0 }.joined(separator: " "))
        }
        return parts.joined(separator: " · ")
    }

    /// "ssh -p 2222 admin@10.0.0.2".
    public var sshCommand: String {
        LaunchTargets.sshCommand(user: target.user, address: target.address, port: target.port)
    }

    /// The text for a failure, with its kind.
    public func failureText(_ error: SSHSessionError) -> String {
        switch error {
        case .hostKeyRejected: return strings("term.closed")
        case .hostKeyChanged: return strings("term.hostKeyChangedBody", ["target": target.title])
        case .authenticationFailed: return strings("term.authFailed")
        case .unsupportedAlgorithms: return strings("term.unsupported")
        case .unreachable(let why):
            return strings("term.unreachable", ["target": "\(target.address):\(target.port)", "error": why])
        case .closed: return strings("term.closed")
        }
    }
}

/// The user's SSH key: generate, import, copy (section 7.2).
@MainActor
public enum SSHKeyManager {
    public static func generate(in store: any SSHSecretStore) -> Curve25519.Signing.PrivateKey {
        let key = Curve25519.Signing.PrivateKey()
        store.setPrivateKey(key)
        return key
    }

    public static func importKey(_ text: String, into store: any SSHSecretStore) throws {
        guard store.setPrivateKey(try SSHKeys.parseOpenSSHPrivateKey(text)) else {
            throw SSHSecretSaveError(status: errSecIO)
        }
    }

    public static func publicLine(_ store: any SSHSecretStore, comment: String) -> String? {
        store.privateKey().map { SSHKeys.authorizedKeysLine($0.publicKey, comment: comment) }
    }
}
