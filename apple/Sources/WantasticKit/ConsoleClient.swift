import CryptoKit
import Foundation

/// A text websocket the console client speaks over. `URLSessionWebSocket`
/// is the real one; tests use an in-memory pair.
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
    case notReady
    case connectionLost
    case timedOut
    case badReply
}

/// The console's encrypted RPC channel (`wss://console.wantastic.app/ws`),
/// spoken natively: X25519 key exchange, then every request and reply sealed
/// with `SessionCipher`. One instance is one signed-in session; requests may
/// run concurrently and are matched to replies by id.
public actor ConsoleClient {
    private let transport: any ConsoleTransport
    private var cipher: SessionCipher?
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    private var readyWaiters: [(token: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var failure: ConsoleError?
    private var reader: Task<Void, Never>?

    public init(transport: any ConsoleTransport) {
        self.transport = transport
    }

    /// Starts reading frames; the channel is ready once the key exchange ends.
    public func start() {
        guard reader == nil else { return }
        reader = Task { [weak self] in
            guard let self else { return }
            do {
                while true {
                    let text = try await transport.receive()
                    await self.handle(text)
                }
            } catch {
                await self.fail(.connectionLost)
            }
        }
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
        guard var sealer = cipher else { throw ConsoleError.notReady }
        let id = UUID().uuidString
        guard let requestObject = try? JSONSerialization.jsonObject(with: request) else { throw ConsoleError.badReply }
        let envelope: [String: Any] = ["id": id, "service": service, "method": method, "request": requestObject]
        let sealed = try sealer.seal(JSONSerialization.data(withJSONObject: envelope))
        cipher = sealer
        let frame = try Self.json(["type": "encrypted", "ciphertext": sealed])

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
                    await self.expire(id, with: .connectionLost)
                }
            }
        }
    }

    public func close() async {
        reader?.cancel()
        await transport.close()
        fail(.connectionLost)
    }

    // MARK: - Frames

    private func handle(_ text: String) async {
        guard var message = Self.object(text) else { return }
        switch message["type"] as? String {
        case "key_exchange":
            await completeKeyExchange(message)
            return
        case "key_exchange_complete", "pong":
            return
        case "encrypted":
            guard var opener = cipher, let sealed = message["ciphertext"] as? String,
                  let plain = try? opener.open(sealed), let inner = Self.object(String(decoding: plain, as: UTF8.self))
            else { return }
            cipher = opener
            message = inner
        default:
            break
        }
        guard let id = message["id"] as? String, let continuation = pending.removeValue(forKey: id) else { return }
        switch message["type"] as? String {
        case "response":
            let response = message["response"] ?? [String: Any]()
            let data = (try? JSONSerialization.data(withJSONObject: response, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
            continuation.resume(returning: data)
        case "error":
            let text = (message["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Request failed"
            continuation.resume(throwing: ConsoleError.refused(text))
        default:
            continuation.resume(throwing: ConsoleError.badReply)
        }
    }

    private func completeKeyExchange(_ message: [String: Any]) async {
        guard let serverKey = (message["server_public_key"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let sessionID = message["session_id"] as? String, !sessionID.isEmpty,
              let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverKey)
        else { return }
        let ours = Curve25519.KeyAgreement.PrivateKey()
        guard let shared = try? ours.sharedSecretFromKeyAgreement(with: peer),
              let reply = try? Self.json(["type": "key_exchange", "client_public_key": ours.publicKey.rawRepresentation.base64EncodedString()])
        else { return }
        cipher = SessionCipher(sharedSecret: shared, sessionID: sessionID)
        try? await transport.send(reply)
        let waiters = readyWaiters
        readyWaiters.removeAll()
        waiters.forEach { $0.continuation.resume() }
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

    private func fail(_ error: ConsoleError) {
        guard failure == nil else { return }
        failure = error
        pending.values.forEach { $0.resume(throwing: error) }
        pending.removeAll()
        readyWaiters.forEach { $0.continuation.resume(throwing: error) }
        readyWaiters.removeAll()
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
    static var console: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
}

extension JSONDecoder {
    static var console: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
