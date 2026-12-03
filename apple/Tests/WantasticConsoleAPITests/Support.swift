import CryptoKit
import Foundation
import WantasticKit

/// One direction of an in-memory websocket.
actor Pipe {
    private var frames: [String] = []
    private var waiters: [CheckedContinuation<String, Error>] = []
    private var closed = false

    func push(_ text: String) {
        if let waiter = waiters.first { waiters.removeFirst(); waiter.resume(returning: text) } else { frames.append(text) }
    }

    func pop() async throws -> String {
        if !frames.isEmpty { return frames.removeFirst() }
        if closed { throw ConsoleError.connectionLost }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func close() {
        closed = true
        waiters.forEach { $0.resume(throwing: ConsoleError.connectionLost) }
        waiters.removeAll()
    }
}

struct PipeTransport: ConsoleTransport {
    let inbound: Pipe
    let outbound: Pipe
    func send(_ text: String) async throws { await outbound.push(text) }
    func receive() async throws -> String { try await inbound.pop() }
    func close() async { await inbound.close() }
}

func jsonObject(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

func jsonText(_ value: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)
}

/// A scripted console on one connection: key exchange (with `tenantID`
/// when it plays a cookie upgrade), then answers requests with `answer`
/// and records plain control frames.
final class ScriptedConsole: @unchecked Sendable {
    let toClient = Pipe()
    let fromClient = Pipe()
    let tenantID: String?
    let answer: @Sendable (_ method: String, _ request: [String: Any]) -> [String: Any]
    private let lock = NSLock()
    private var _controls: [String] = []
    private var _methods: [String] = []
    private var cipher: SessionCipher?

    init(tenantID: String?, answer: @escaping @Sendable (String, [String: Any]) -> [String: Any] = { _, _ in [:] }) {
        self.tenantID = tenantID
        self.answer = answer
    }

    var transport: PipeTransport { PipeTransport(inbound: toClient, outbound: fromClient) }
    var controls: [String] { lock.withLock { _controls } }
    var methods: [String] { lock.withLock { _methods } }

    /// Runs the console side until the connection drops.
    func run() async {
        do {
            let server = Curve25519.KeyAgreement.PrivateKey()
            var frame: [String: Any] = ["type": "key_exchange", "server_public_key": server.publicKey.rawRepresentation.base64EncodedString(),
                                        "session_id": "s"]
            if let tenantID { frame["tenant_id"] = tenantID }
            await toClient.push(jsonText(frame))
            let hello = jsonObject(try await fromClient.pop())
            let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(base64Encoded: hello["client_public_key"] as! String)!)
            var c = SessionCipher(sharedSecret: try server.sharedSecretFromKeyAgreement(with: key), sessionID: "s")
            await toClient.push(jsonText(["type": "key_exchange_complete", "success": true]))
            while true {
                let message = jsonObject(try await fromClient.pop())
                if message["type"] as? String != "encrypted" {
                    let peer = (message["payload"] as? [String: Any])?["peer_id"] as? String ?? ""
                    lock.withLock { _controls.append("\(message["type"] as? String ?? ""):\(peer)") }
                    continue
                }
                let request = jsonObject(String(decoding: try c.open(message["ciphertext"] as! String), as: UTF8.self))
                let method = request["method"] as? String ?? ""
                lock.withLock { _methods.append(method) }
                let body = answer(method, request["request"] as? [String: Any] ?? [:])
                let reply: [String: Any] = ["id": request["id"]!, "type": "response", "response": body]
                await toClient.push(jsonText(["type": "encrypted", "ciphertext": try c.seal(Data(jsonText(reply).utf8))]))
                cipher = c
            }
        } catch {}
    }

    /// Pushes an event sealed... events need the cipher; tests use plain
    /// (unencrypted) event frames, which the client accepts the same way.
    func pushPlainEvent(_ event: [String: Any]) async {
        await toClient.push(jsonText(event))
    }

    func drop() async {
        await toClient.close()
    }
}

/// Hands out scripted consoles in order, one per connection.
final class ConsoleQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var consoles: [ScriptedConsole]
    private(set) var tokens: [String?] = []

    init(_ consoles: [ScriptedConsole]) {
        self.consoles = consoles
    }

    func next(token: String?) -> any ConsoleTransport {
        lock.withLock {
            tokens.append(token)
            let console = consoles.isEmpty ? ScriptedConsole(tenantID: nil) : consoles.removeFirst()
            Task { await console.run() }
            return console.transport
        }
    }

    var usedTokens: [String?] { lock.withLock { tokens } }
}
