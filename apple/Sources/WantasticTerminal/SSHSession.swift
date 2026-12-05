import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Why a session could not start or ended.
public enum SSHSessionError: Error, Equatable, Sendable {
    /// The user declined the host key on first use.
    case hostKeyRejected
    /// The host key differs from the saved one: blocked, never accepted.
    case hostKeyChanged(saved: String, presented: String)
    /// Every offered user name / password / key was refused.
    case authenticationFailed
    /// No common key exchange, host key or cipher (an older server, section 7.2).
    case unsupportedAlgorithms
    /// The TCP connection failed or timed out.
    case unreachable(String)
    /// The connection ended.
    case closed
}

/// What the host-key check decides (TOFU, section 7.2).
public enum HostKeyDecision: Sendable {
    case trust
    case reject
    case changed(saved: String)
}

/// What a terminal needs from an SSH shell: the real `SSHSession`, or (in
/// the iOS app's Debug UI fixtures) a scripted one that never opens a socket.
public protocol SSHShellSession: AnyObject, Sendable {
    var checkHostKey: (@Sendable (_ algorithm: String, _ fingerprint: String) async -> HostKeyDecision)? { get set }
    var onOutput: (@Sendable ([UInt8]) -> Void)? { get set }
    var onClose: (@Sendable (SSHSessionError?) -> Void)? { get set }
    var hostFingerprint: String? { get }
    var hostAlgorithm: String? { get }
    func start() async throws
    func write(_ bytes: [UInt8])
    func resize(columns: Int, rows: Int)
    func close()
}

/// One interactive shell over swift-nio-ssh: TCP → SSH transport →
/// session channel with a PTY and a shell. Output arrives on `onOutput`
/// (any thread); input and window changes are sent with `write` / `resize`.
public final class SSHSession: SSHShellSession, @unchecked Sendable {
    public struct Config: Sendable {
        public var host: String
        public var port: Int
        public var user: String
        public var password: String?
        public var privateKey: Curve25519.Signing.PrivateKey?
        public var columns: Int
        public var rows: Int
        public var term: String

        public init(host: String, port: Int = 22, user: String, password: String? = nil,
                    privateKey: Curve25519.Signing.PrivateKey? = nil, columns: Int = 80, rows: Int = 24,
                    term: String = "xterm-256color") {
            self.host = host
            self.port = port
            self.user = user
            self.password = password
            self.privateKey = privateKey
            self.columns = columns
            self.rows = rows
            self.term = term
        }
    }

    public let config: Config

    // Thread safety: the callbacks and the host key are read on NIO's event
    // loop threads and may be set from any thread, so every access goes
    // through `lock`. Setting them before `start()` remains the intended use;
    // a later change simply applies to the next event.

    /// Decides on the presented host key (algorithm, fingerprint).
    public var checkHostKey: (@Sendable (_ algorithm: String, _ fingerprint: String) async -> HostKeyDecision)? {
        get { lock.withLock { _checkHostKey } }
        set { lock.withLock { _checkHostKey = newValue } }
    }
    public var onOutput: (@Sendable ([UInt8]) -> Void)? {
        get { lock.withLock { _onOutput } }
        set { lock.withLock { _onOutput = newValue } }
    }
    /// The shell ended (nil: normally, e.g. `exit`).
    public var onClose: (@Sendable (SSHSessionError?) -> Void)? {
        get { lock.withLock { _onClose } }
        set { lock.withLock { _onClose = newValue } }
    }

    /// The host key the server presented, once known.
    public var hostFingerprint: String? { lock.withLock { _hostFingerprint } }
    public var hostAlgorithm: String? { lock.withLock { _hostAlgorithm } }

    private let lock = NSLock()
    private var _checkHostKey: (@Sendable (_ algorithm: String, _ fingerprint: String) async -> HostKeyDecision)?
    private var _onOutput: (@Sendable ([UInt8]) -> Void)?
    private var _onClose: (@Sendable (SSHSessionError?) -> Void)?
    private var _hostFingerprint: String?
    private var _hostAlgorithm: String?
    private var channel: Channel?
    private var shell: Channel?
    private var closed = false
    private var lastError: SSHSessionError?

    public init(config: Config) {
        self.config = config
    }

    /// Connects, authenticates and opens the shell. Throws `SSHSessionError`.
    public func start() async throws {
        let userAuth = UserAuthDelegate(user: config.user, password: config.password, key: config.privateKey)
        let serverAuth = ServerAuthDelegate { [weak self] key in
            guard let self else { return .reject }
            let line = String(openSSHPublicKey: key)
            let parsed = SSHKeys.fingerprint(openSSHLine: line)
            let algorithm = parsed?.algorithm ?? "?"
            let fingerprint = parsed?.fingerprint ?? "?"
            self.lock.withLock {
                self._hostAlgorithm = algorithm
                self._hostFingerprint = fingerprint
            }
            let decision = await self.checkHostKey?(algorithm, fingerprint) ?? .reject
            if case .changed(let saved) = decision {
                self.record(.hostKeyChanged(saved: saved, presented: fingerprint))
            } else if case .reject = decision {
                self.record(.hostKeyRejected)
            }
            return decision
        }
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(10))
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let handler = NIOSSHHandler(
                        role: .client(.init(userAuthDelegate: userAuth, serverAuthDelegate: serverAuth)),
                        allocator: channel.allocator, inboundChildChannelInitializer: nil)
                    try channel.pipeline.syncOperations.addHandler(handler)
                    try channel.pipeline.syncOperations.addHandler(ErrorCatcher { [weak self] error in
                        self?.record(Self.map(error, userAuth: userAuth))
                    })
                }
            }
        let channel: Channel
        do {
            channel = try await bootstrap.connect(host: config.host, port: config.port).get()
        } catch {
            throw SSHSessionError.unreachable(Self.describe(error))
        }
        lock.withLock { self.channel = channel }
        channel.closeFuture.whenComplete { [weak self] _ in self?.finish() }

        let shellPromise = channel.eventLoop.makePromise(of: Channel.self)
        let config = self.config
        let output: @Sendable ([UInt8]) -> Void = { [weak self] bytes in self?.onOutput?(bytes) }
        channel.pipeline.handler(type: NIOSSHHandler.self).whenComplete { result in
            switch result {
            case .success(let ssh):
                ssh.createChannel(shellPromise) { child, type in
                    guard type == .session else {
                        return child.eventLoop.makeFailedFuture(SSHSessionError.closed)
                    }
                    return child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(ShellHandler(config: config, output: output))
                    }.flatMap {
                        child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                    }
                }
            case .failure(let error):
                shellPromise.fail(error)
            }
        }
        do {
            let shell = try await shellPromise.futureResult.get()
            lock.withLock { self.shell = shell }
            shell.closeFuture.whenComplete { [weak self] _ in
                self?.close()
            }
        } catch {
            channel.close(promise: nil)
            if let recorded = lock.withLock({ lastError }) { throw recorded }
            throw Self.map(error, userAuth: userAuth)
        }
    }

    /// Keystrokes and pastes.
    public func write(_ bytes: [UInt8]) {
        guard let shell = lock.withLock({ self.shell }), !bytes.isEmpty else { return }
        var buffer = shell.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        shell.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
    }

    /// The terminal resized (`window-change`).
    public func resize(columns: Int, rows: Int) {
        guard let shell = lock.withLock({ self.shell }), columns > 0, rows > 0 else { return }
        let event = SSHChannelRequestEvent.WindowChangeRequest(terminalCharacterWidth: columns, terminalRowHeight: rows,
                                                               terminalPixelWidth: 0, terminalPixelHeight: 0)
        shell.triggerUserOutboundEvent(event, promise: nil)
    }

    public func close() {
        let channel = lock.withLock { self.channel }
        channel?.close(promise: nil)
    }

    private func record(_ error: SSHSessionError) {
        lock.withLock {
            if lastError == nil { lastError = error }
        }
    }

    private func finish() {
        let (wasClosed, error, callback) = lock.withLock { () -> (Bool, SSHSessionError?, (@Sendable (SSHSessionError?) -> Void)?) in
            let was = closed
            closed = true
            return (was, lastError, _onClose)
        }
        if !wasClosed { callback?(error) }
    }

    static func map(_ error: Error, userAuth: UserAuthDelegate) -> SSHSessionError {
        if let e = error as? SSHSessionError { return e }
        if userAuth.exhausted { return .authenticationFailed }
        if let ssh = error as? NIOSSHError {
            switch ssh.type {
            case .keyExchangeNegotiationFailure, .unknownPublicKey, .unknownSignature, .invalidHostKeyForKeyExchange,
                 .unsupportedVersion:
                return .unsupportedAlgorithms
            case .tcpShutdown:
                return .closed
            default:
                return .unreachable(String(describing: ssh.type))
            }
        }
        if error is ChannelError { return .closed }
        return .unreachable(describe(error))
    }

    static func describe(_ error: Error) -> String {
        if let io = error as? IOError { return String(cString: strerror(io.errnoCode)) }
        if let c = error as? ChannelError, case .connectTimeout = c { return "timeout" }
        return String(describing: error)
    }
}

/// Offers the key (when there is one and the server accepts keys), then
/// the password; then gives up.
final class UserAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let user: String
    private let password: String?
    private let key: Curve25519.Signing.PrivateKey?
    private var triedKey = false
    private var triedPassword = false
    private let lock = NSLock()
    private(set) var exhausted = false

    init(user: String, password: String?, key: Curve25519.Signing.PrivateKey?) {
        self.user = user
        self.password = password
        self.key = key
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        lock.lock()
        defer { lock.unlock() }
        if let key, !triedKey, availableMethods.contains(.publicKey) {
            triedKey = true
            nextChallengePromise.succeed(.init(username: user, serviceName: "",
                                               offer: .privateKey(.init(privateKey: NIOSSHPrivateKey(ed25519Key: key)))))
            return
        }
        if let password, !password.isEmpty, !triedPassword, availableMethods.contains(.password) {
            triedPassword = true
            nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .password(.init(password: password))))
            return
        }
        exhausted = true
        nextChallengePromise.fail(SSHSessionError.authenticationFailed)
    }
}

/// Asks the app (TOFU sheet, known hosts) about the server's key.
final class ServerAuthDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let decide: @Sendable (NIOSSHPublicKey) async -> HostKeyDecision

    init(decide: @escaping @Sendable (NIOSSHPublicKey) async -> HostKeyDecision) {
        self.decide = decide
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let decide = self.decide
        Task {
            switch await decide(hostKey) {
            case .trust: validationCompletePromise.succeed(())
            case .reject: validationCompletePromise.fail(SSHSessionError.hostKeyRejected)
            case .changed(let saved):
                let presented = SSHKeys.fingerprint(openSSHLine: String(openSSHPublicKey: hostKey))?.fingerprint ?? "?"
                validationCompletePromise.fail(SSHSessionError.hostKeyChanged(saved: saved, presented: presented))
            }
        }
    }
}

/// The session channel: PTY and shell requests, then the output.
final class ShellHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let config: SSHSession.Config
    private let output: @Sendable ([UInt8]) -> Void

    init(config: SSHSession.Config, output: @escaping @Sendable ([UInt8]) -> Void) {
        self.config = config
        self.output = output
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive { requestShell(context) }
    }

    func channelActive(context: ChannelHandlerContext) {
        requestShell(context)
        context.fireChannelActive()
    }

    private var requested = false

    private func requestShell(_ context: ChannelHandlerContext) {
        guard !requested else { return }
        requested = true
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: config.term, terminalCharacterWidth: config.columns, terminalRowHeight: config.rows,
            terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: SSHTerminalModes([:]))
        context.triggerUserOutboundEvent(pty, promise: nil)
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = message.data else { return }
        output(Array(buffer.readableBytesView))
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is SSHChannelRequestEvent.ExitStatus || event is SSHChannelRequestEvent.ExitSignal {
            context.close(promise: nil)
        } else if let e = event as? ChannelEvent, e == .inputClosed {
            context.close(promise: nil)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Records the connection's first error (auth, key exchange) before it closes.
final class ErrorCatcher: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any
    private let onError: @Sendable (Error) -> Void

    init(onError: @escaping @Sendable (Error) -> Void) {
        self.onError = onError
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.fireChannelRead(data)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        onError(error)
        context.close(promise: nil)
    }
}
