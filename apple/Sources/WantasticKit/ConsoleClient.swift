import CryptoKit
import Foundation

/// A text websocket the console client speaks over.
/// `URLSessionConsoleTransport` is the real one; tests use an in-memory pair.
public protocol ConsoleTransport: Sendable {
    func send(_ text: String) async throws
    /// The next text frame; throws when the connection ends.
    func receive() async throws -> String
    func close() async
}

/// Errors a console call can end with.
public enum ConsoleError: Error, Equatable, Sendable {
    /// The console refused the request; the message is safe to show.
    case refused(String)
    /// Too many attempts (`RATE_LIMIT_EXCEEDED`); try again after
    /// `retryAfter` seconds. The message is safe to show.
    case rateLimited(String, retryAfter: Int)
    case notReady
    case connectionLost
    case timedOut
    case badReply
}

/// An unsolicited frame the console pushes: `peer_event`, `peer_status`,
/// `topology_event`, `links_event`, `wisp_event` or `event`. `payload` is
/// the frame's `payload` object as JSON (`{}` when it has none).
public struct ConsoleEvent: Sendable, Equatable {
    public let type: String
    public let payload: Data

    public init(type: String, payload: Data) {
        self.type = type
        self.payload = payload
    }

    /// The event types the console sends without a request id.
    public static let types: Set<String> = [
        "peer_event", "peer_status", "topology_event", "links_event", "wisp_event", "event",
    ]
}

/// The plain (unsealed) control frames a client sends about one peer.
public enum ConsoleControl: String, Sendable {
    case subscribePeer = "subscribe_peer"
    case unsubscribePeer = "unsubscribe_peer"
}

/// The console's encrypted RPC channel (`wss://console.wantastic.app/ws`),
/// spoken natively: X25519 key exchange, then every request and reply sealed
/// with `SessionCipher`. One instance is one connection: requests may run
/// concurrently and are matched to replies by id; a reconnect is a new
/// instance (a new key exchange and cipher).
///
/// The channel is ready only once the console confirms the key exchange
/// (`key_exchange_complete`); a request sealed before that would reach a
/// console that has no key yet.
public actor ConsoleClient {
    private let transport: any ConsoleTransport
    /// The cipher in use once the console confirmed the exchange.
    private var cipher: SessionCipher?
    /// The cipher derived from the console's key, until it confirms.
    private var offered: SessionCipher?
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    private var streams: [String: AsyncThrowingStream<Data, Error>.Continuation] = [:]
    private var readyWaiters: [(token: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var closeWaiters: [CheckedContinuation<ConsoleError, Never>] = []
    private var failure: ConsoleError?
    private var reader: Task<Void, Never>?
    private let eventSink: AsyncStream<ConsoleEvent>.Continuation

    /// The account the socket is signed in as, from the `key_exchange`
    /// frame. The console names it only on an upgrade with a valid
    /// `tenant_session` cookie; nil means an anonymous socket.
    public private(set) var tenantID: String?

    /// Unsolicited events, in arrival order. Ends when the connection ends.
    public nonisolated let events: AsyncStream<ConsoleEvent>

    public init(transport: any ConsoleTransport) {
        self.transport = transport
        let (stream, sink) = AsyncStream<ConsoleEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        events = stream
        eventSink = sink
    }

    /// Starts reading frames; the channel is ready once the key exchange ends.
    public func start() {
        guard reader == nil, failure == nil else { return }
        reader = Task { [weak self, transport] in
            do {
                while true {
                    let text = try await transport.receive()
                    guard let self else { return }
                    await self.handle(text)
                }
            } catch {
                await self?.fail(.connectionLost)
            }
        }
    }

    /// Starts the channel and waits for the key exchange to complete.
    /// Returns the signed-in account (`tenant_id` of the key exchange), nil
    /// for an anonymous socket.
    @discardableResult
    public func connect(timeout: Duration = .seconds(20)) async throws -> String? {
        try await waitReady(timeout: timeout)
        return tenantID
    }

    /// Calls `service.method` with a typed request and decodes the response.
    public func call<Request: Encodable & Sendable, Response: Decodable & Sendable>(
        _ service: String, _ method: String, _ request: Request, as: Response.Type = Response.self,
        timeout: Duration = .seconds(30)
    ) async throws -> Response {
        let body = try JSONEncoder.console.encode(request)
        let reply = try await call(service, method, json: body, timeout: timeout)
        do {
            return try JSONDecoder.console.decode(Response.self, from: reply)
        } catch {
            throw ConsoleError.badReply
        }
    }

    /// Calls `service.method` with a JSON request body; returns the response
    /// object as JSON (`{}` when the console sent none).
    public func call(_ service: String, _ method: String, json request: Data = Data("{}".utf8), timeout: Duration = .seconds(30)) async throws -> Data {
        try await waitReady(timeout: timeout)
        let (id, frame) = try seal(service, method, request)

        // The reply waiter is registered before the frame goes out, so a fast
        // reply always finds it; the timer releases it if no reply comes.
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.expire(id)
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            if let failure {
                continuation.resume(throwing: failure)
                return
            }
            pending[id] = continuation
            Task { [transport] in
                do {
                    try await transport.send(frame)
                } catch {
                    self.expire(id, with: .connectionLost)
                }
            }
        }
    }

    /// Calls a streaming method (for example `PingTenantPeer`): the console
    /// answers `stream_started`, then one `stream_data` per item and
    /// `stream_end`. Each item's JSON is yielded; the stream ends with
    /// `stream_end` and throws on an error frame, a lost connection or when
    /// `timeout` passes first.
    public func stream(_ service: String, _ method: String, json request: Data,
                       timeout: Duration = .seconds(60)) async throws -> AsyncThrowingStream<Data, Error> {
        try await waitReady(timeout: timeout)
        let (id, frame) = try seal(service, method, request)
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        streams[id] = continuation
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.endStream(id, throwing: .timedOut)
        }
        continuation.onTermination = { [weak self] _ in
            timer.cancel()
            Task { await self?.dropStream(id) }
        }
        do {
            try await transport.send(frame)
        } catch {
            endStream(id, throwing: .connectionLost)
        }
        return stream
    }

    /// Sends a plain control frame about one peer
    /// (`{"type":"subscribe_peer","payload":{"peer_id":…}}`).
    public func send(_ control: ConsoleControl, peerID: String) async throws {
        try await waitReady(timeout: .seconds(20))
        let frame = try Self.json(["type": control.rawValue, "payload": ["peer_id": peerID]])
        try await transport.send(frame)
    }

    /// Waits until the connection ends; returns why.
    public func closed() async -> ConsoleError {
        if let failure { return failure }
        return await withCheckedContinuation { closeWaiters.append($0) }
    }

    public func close() async {
        reader?.cancel()
        await transport.close()
        fail(.connectionLost)
    }

    // MARK: - Frames

    private func seal(_ service: String, _ method: String, _ request: Data) throws -> (id: String, frame: String) {
        guard var sealer = cipher else { throw ConsoleError.notReady }
        let id = UUID().uuidString
        guard let requestObject = try? JSONSerialization.jsonObject(with: request) else { throw ConsoleError.badReply }
        let envelope: [String: Any] = ["id": id, "service": service, "method": method, "request": requestObject]
        let sealed = try sealer.seal(JSONSerialization.data(withJSONObject: envelope))
        cipher = sealer
        return (id, try Self.json(["type": "encrypted", "ciphertext": sealed]))
    }

    private func handle(_ text: String) async {
        guard var message = Self.object(text) else { return }
        switch message["type"] as? String {
        case "key_exchange":
            await offerKeyExchange(message)
            return
        case "key_exchange_complete":
            confirmKeyExchange()
            return
        case "pong":
            return
        case "encrypted":
            // A frame the console sealed after it took our key may arrive
            // just before its confirmation.
            let usingOffered = cipher == nil
            guard var opener = cipher ?? offered, let sealed = message["ciphertext"] as? String,
                  let plain = try? opener.open(sealed), let inner = Self.object(String(decoding: plain, as: UTF8.self))
            else { return }
            if usingOffered { offered = opener } else { cipher = opener }
            message = inner
        default:
            break
        }
        let type = message["type"] as? String ?? ""
        guard let id = message["id"] as? String, !id.isEmpty, pending[id] != nil || streams[id] != nil else {
            if ConsoleEvent.types.contains(type) {
                let payload = message["payload"] ?? [String: Any]()
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
                eventSink.yield(ConsoleEvent(type: type, payload: data))
            }
            return
        }
        if streams[id] != nil {
            switch type {
            case "stream_started":
                break
            case "stream_data":
                streams[id]?.yield(Self.responseData(message))
            case "response":
                streams[id]?.yield(Self.responseData(message))
                endStream(id)
            case "stream_end":
                endStream(id)
            case "error":
                endStream(id, throwing: Self.error(from: message))
            default:
                endStream(id, throwing: .badReply)
            }
            return
        }
        guard let continuation = pending.removeValue(forKey: id) else { return }
        switch type {
        case "response":
            continuation.resume(returning: Self.responseData(message))
        case "error":
            continuation.resume(throwing: Self.error(from: message))
        default:
            continuation.resume(throwing: ConsoleError.badReply)
        }
    }

    /// The console's key: derive the session cipher and answer with ours.
    /// Requests use the cipher only once the console confirms.
    private func offerKeyExchange(_ message: [String: Any]) async {
        guard let serverKey = (message["server_public_key"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let sessionID = message["session_id"] as? String, !sessionID.isEmpty,
              let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverKey)
        else { return }
        let ours = Curve25519.KeyAgreement.PrivateKey()
        guard let shared = try? ours.sharedSecretFromKeyAgreement(with: peer),
              let reply = try? Self.json(["type": "key_exchange", "client_public_key": ours.publicKey.rawRepresentation.base64EncodedString()])
        else { return }
        tenantID = (message["tenant_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        offered = SessionCipher(sharedSecret: shared, sessionID: sessionID)
        do {
            try await transport.send(reply)
        } catch {
            fail(.connectionLost)
        }
    }

    private func confirmKeyExchange() {
        guard cipher == nil, let ready = offered else { return }
        cipher = ready
        offered = nil
        let waiters = readyWaiters
        readyWaiters.removeAll()
        waiters.forEach { $0.continuation.resume() }
    }

    private static func responseData(_ message: [String: Any]) -> Data {
        let response = message["response"] ?? [String: Any]()
        return (try? JSONSerialization.data(withJSONObject: response, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
    }

    /// An error frame: the console's sanitised text, and for rate limits
    /// (`response.rate_limited`) the wait it asks for.
    static func error(from message: [String: Any]) -> ConsoleError {
        let text = (message["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Request failed"
        if let detail = message["response"] as? [String: Any],
           detail["rate_limited"] as? Bool == true || detail["error_code"] as? String == "RATE_LIMIT_EXCEEDED" {
            let wait = (detail["retry_after"] as? NSNumber)?.intValue
                ?? (detail["retry_after"] as? String).flatMap { Int($0) } ?? 0
            return .rateLimited(text, retryAfter: wait)
        }
        return .refused(text)
    }

    // MARK: - State

    private func waitReady(timeout: Duration) async throws {
        if let failure { throw failure }
        if cipher != nil { return }
        start()
        let token = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.expireReady(token)
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if let failure {
                continuation.resume(throwing: failure)
            } else if cipher != nil {
                continuation.resume()
            } else {
                readyWaiters.append((token, continuation))
            }
        }
    }

    private func expireReady(_ token: UUID) {
        guard let index = readyWaiters.firstIndex(where: { $0.token == token }) else { return }
        readyWaiters.remove(at: index).continuation.resume(throwing: ConsoleError.timedOut)
    }

    private func expire(_ id: String, with error: ConsoleError = .timedOut) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func endStream(_ id: String, throwing error: ConsoleError? = nil) {
        guard let stream = streams.removeValue(forKey: id) else { return }
        if let error { stream.finish(throwing: error) } else { stream.finish() }
    }

    private func dropStream(_ id: String) {
        streams.removeValue(forKey: id)
    }

    private func fail(_ error: ConsoleError) {
        guard failure == nil else { return }
        failure = error
        pending.values.forEach { $0.resume(throwing: error) }
        pending.removeAll()
        streams.values.forEach { $0.finish(throwing: error) }
        streams.removeAll()
        readyWaiters.forEach { $0.continuation.resume(throwing: error) }
        readyWaiters.removeAll()
        closeWaiters.forEach { $0.resume(returning: error) }
        closeWaiters.removeAll()
        eventSink.finish()
    }

    // MARK: - JSON

    private static func object(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }
}

extension JSONEncoder {
    /// The console's protobuf JSON uses snake_case field names.
    public static var console: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
}

extension JSONDecoder {
    /// Snake_case keys to camelCase properties. Models decode leniently
    /// (`FlexInt64`, `FlexDate`): replies mix protojson and encoding/json.
    public static var console: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
