import CryptoKit
import Foundation
import Testing
@testable import WantasticKit

/// One direction of an in-memory websocket.
private actor Pipe {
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

private struct PipeTransport: ConsoleTransport {
    let inbound: Pipe
    let outbound: Pipe
    func send(_ text: String) async throws { await outbound.push(text) }
    func receive() async throws -> String { try await inbound.pop() }
    func close() async { await inbound.close() }
}

private func object(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

private func json(_ value: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)
}

/// Plays the hub/portal side: key exchange, then answers each request.
private func runConsole(toClient: Pipe, fromClient: Pipe) async throws {
    let server = Curve25519.KeyAgreement.PrivateKey()
    await toClient.push(json(["type": "key_exchange", "server_public_key": server.publicKey.rawRepresentation.base64EncodedString(), "session_id": "s-1"]))
    let hello = object(try await fromClient.pop())
    let clientKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(base64Encoded: hello["client_public_key"] as! String)!)
    var cipher = SessionCipher(sharedSecret: try server.sharedSecretFromKeyAgreement(with: clientKey), sessionID: "s-1")
    await toClient.push(json(["type": "key_exchange_complete", "success": true]))
    while true {
        let frame = object(try await fromClient.pop())
        let request = object(String(decoding: try cipher.open(frame["ciphertext"] as! String), as: UTF8.self))
        let id = request["id"] as! String
        let reply: [String: Any] = request["method"] as? String == "Fail"
            ? ["id": id, "type": "error", "error": "permission denied"]
            : ["id": id, "type": "response", "response": ["peer_count": 3, "echo": (request["request"] as? [String: Any])?["account_id"] ?? ""]]
        await toClient.push(json(["type": "encrypted", "ciphertext": try cipher.seal(Data(json(reply).utf8))]))
    }
}

private struct Ask: Encodable, Sendable { let accountId: String }
private struct Answer: Decodable, Sendable { let peerCount: Int; let echo: String }

@Suite struct ConsoleClientTests {
    @Test func callsOverTheEncryptedChannel() async throws {
        let toClient = Pipe(), fromClient = Pipe()
        let console = Task { try await runConsole(toClient: toClient, fromClient: fromClient) }
        defer { console.cancel() }
        let client = ConsoleClient(transport: PipeTransport(inbound: toClient, outbound: fromClient))

        let answer = try await client.call("TenantPortalService", "GetDashboard", Ask(accountId: "acc-1"), as: Answer.self)
        #expect(answer.peerCount == 3)
        #expect(answer.echo == "acc-1")

        // Requests in flight together are matched to their own replies.
        async let a = client.call("TenantPortalService", "A", Ask(accountId: "a"), as: Answer.self)
        async let b = client.call("TenantPortalService", "B", Ask(accountId: "b"), as: Answer.self)
        let (ra, rb) = try await (a, b)
        #expect(ra.echo == "a" && rb.echo == "b")
    }

    @Test func surfacesTheConsolesRefusal() async throws {
        let toClient = Pipe(), fromClient = Pipe()
        let console = Task { try await runConsole(toClient: toClient, fromClient: fromClient) }
        defer { console.cancel() }
        let client = ConsoleClient(transport: PipeTransport(inbound: toClient, outbound: fromClient))
        await #expect(throws: ConsoleError.refused("permission denied")) {
            _ = try await client.call("TenantPortalService", "Fail", Ask(accountId: "x"), as: Answer.self)
        }
    }

    @Test func timesOutWithoutAKeyExchange() async throws {
        let client = ConsoleClient(transport: PipeTransport(inbound: Pipe(), outbound: Pipe()))
        await #expect(throws: ConsoleError.timedOut) {
            _ = try await client.call("S", "M", json: Data("{}".utf8), timeout: .milliseconds(200))
        }
    }
}
