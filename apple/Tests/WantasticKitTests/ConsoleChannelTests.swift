import CryptoKit
import Foundation
import Network
import Testing
@testable import WantasticKit

/// One direction of an in-memory websocket.
actor FramePipe {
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

struct FrameTransport: ConsoleTransport {
    let inbound: FramePipe
    let outbound: FramePipe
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

/// The console side of one connection, driven step by step by a test (one
/// step at a time, so its cipher needs no lock).
final class FakeConsole: @unchecked Sendable {
    let toClient = FramePipe()
    let fromClient = FramePipe()
    private var cipher: SessionCipher?

    var transport: FrameTransport { FrameTransport(inbound: toClient, outbound: fromClient) }

    /// Sends key_exchange and reads the client's key; does not confirm.
    func offer(tenantID: String? = nil) async throws {
        let server = Curve25519.KeyAgreement.PrivateKey()
        var frame: [String: Any] = ["type": "key_exchange", "server_public_key": server.publicKey.rawRepresentation.base64EncodedString(),
                                    "session_id": "s-1"]
        if let tenantID { frame["tenant_id"] = tenantID }
        await toClient.push(json(frame))
        let hello = object(try await fromClient.pop())
        let clientKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(base64Encoded: hello["client_public_key"] as! String)!)
        cipher = SessionCipher(sharedSecret: try server.sharedSecretFromKeyAgreement(with: clientKey), sessionID: "s-1")
    }

    func confirm() async {
        await toClient.push(json(["type": "key_exchange_complete", "success": true]))
    }

    /// The next sealed request from the client.
    func nextRequest() async throws -> [String: Any] {
        let frame = object(try await fromClient.pop())
        return object(String(decoding: try cipher!.open(frame["ciphertext"] as! String), as: UTF8.self))
    }

    /// The next plain frame from the client.
    func nextPlain() async throws -> [String: Any] {
        object(try await fromClient.pop())
    }

    func sendSealed(_ message: [String: Any]) async throws {
        await toClient.push(json(["type": "encrypted", "ciphertext": try cipher!.seal(Data(json(message).utf8))]))
    }

    func drop() async {
        await toClient.close()
    }
}

@Suite struct ConsoleChannelTests {
    @Test func readyOnlyAfterTheConsoleConfirmsTheKeyExchange() async throws {
        let console = FakeConsole()
        let client = ConsoleClient(transport: console.transport)
        let call = Task { try await client.call("S", "M", json: Data("{}".utf8), timeout: .seconds(5)) }
        try await console.offer()
        // No request may go out before key_exchange_complete.
        try await Task.sleep(for: .milliseconds(100))
        #expect(await console.fromClient.isEmptyForTest)
        await console.confirm()
        let request = try await console.nextRequest()
        #expect(request["method"] as? String == "M")
        try await console.sendSealed(["id": request["id"]!, "type": "response", "response": ["ok": true]])
        let reply = try await call.value
        #expect(String(decoding: reply, as: UTF8.self).contains("ok"))
    }

    @Test func exposesTheAccountOfACookieUpgrade() async throws {
        let console = FakeConsole()
        let client = ConsoleClient(transport: console.transport)
        let connect = Task { try await client.connect(timeout: .seconds(5)) }
        try await console.offer(tenantID: "acme")
        await console.confirm()
        #expect(try await connect.value == "acme")

        let anonymous = FakeConsole()
        let other = ConsoleClient(transport: anonymous.transport)
        let second = Task { try await other.connect(timeout: .seconds(5)) }
        try await anonymous.offer()
        await anonymous.confirm()
        #expect(try await second.value == nil)
    }

    @Test func unsolicitedFramesReachTheEventStream() async throws {
        let console = FakeConsole()
        let client = ConsoleClient(transport: console.transport)
        let connect = Task { try await client.connect(timeout: .seconds(5)) }
        try await console.offer(tenantID: "acme")
        await console.confirm()
        _ = try await connect.value

        try await console.sendSealed(["type": "peer_event", "payload": ["type": "status_change", "peerId": "p1", "isOnline": false]])
        try await console.sendSealed(["type": "topology_event", "payload": ["kind": "invalidate"]])
        var iterator = client.events.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first?.type == "peer_event")
        let payload = try #require(first).payload
        #expect(String(decoding: payload, as: UTF8.self).contains("p1"))
        #expect(await iterator.next()?.type == "topology_event")
    }

    @Test func subscribeFramesArePlainWithAPayload() async throws {
        let console = FakeConsole()
        let client = ConsoleClient(transport: console.transport)
        let connect = Task { try await client.connect(timeout: .seconds(5)) }
        try await console.offer(tenantID: "acme")
        await console.confirm()
        _ = try await connect.value

        try await client.send(.subscribePeer, peerID: "p1")
        let frame = try await console.nextPlain()
        #expect(frame["type"] as? String == "subscribe_peer")
        #expect((frame["payload"] as? [String: Any])?["peer_id"] as? String == "p1")
        try await client.send(.unsubscribePeer, peerID: "p1")
        #expect(try await console.nextPlain()["type"] as? String == "unsubscribe_peer")
    }

    @Test func streamsCollectStreamDataUntilStreamEnd() async throws {
        let console = FakeConsole()
        let client = ConsoleClient(transport: console.transport)
        let connect = Task { try await client.connect(timeout: .seconds(5)) }
        try await console.offer(tenantID: "acme")
        await console.confirm()
        _ = try await connect.value

        let stream = try await client.stream("TenantPeerService", "PingTenantPeer", json: Data(#"{"peer_id":"p1"}"#.utf8))
        let request = try await console.nextRequest()
        let id = request["id"]!
        try await console.sendSealed(["id": id, "type": "stream_started"])
        try await console.sendSealed(["id": id, "type": "stream_data", "response": ["sequence": 1, "rtt_ms": 12.5, "success": true]])
        try await console.sendSealed(["id": id, "type": "stream_data", "response": ["is_summary": true, "packets_sent": 1]])
        try await console.sendSealed(["id": id, "type": "stream_end"])
        var items: [Data] = []
        for try await item in stream { items.append(item) }
        #expect(items.count == 2)
    }

    @Test func rateLimitErrorsCarryTheWait() async throws {
        let console = FakeConsole()
        let client = ConsoleClient(transport: console.transport)
        let connect = Task { try await client.connect(timeout: .seconds(5)) }
        try await console.offer(tenantID: "acme")
        await console.confirm()
        _ = try await connect.value

        let call = Task { try await client.call("TenantPortalService", "DeleteTenantAccount", json: Data("{}".utf8)) }
        let request = try await console.nextRequest()
        try await console.sendSealed([
            "id": request["id"]!, "type": "error", "error": "Too many password attempts. Please wait 600 seconds.",
            "response": ["rate_limited": true, "retry_after": 600, "error_code": "RATE_LIMIT_EXCEEDED"],
        ])
        await #expect(throws: ConsoleError.rateLimited("Too many password attempts. Please wait 600 seconds.", retryAfter: 600)) {
            _ = try await call.value
        }
    }

    @Test func aDroppedConnectionEndsCallsEventsAndReportsClosed() async throws {
        let console = FakeConsole()
        let client = ConsoleClient(transport: console.transport)
        let connect = Task { try await client.connect(timeout: .seconds(5)) }
        try await console.offer(tenantID: "acme")
        await console.confirm()
        _ = try await connect.value

        let call = Task { try await client.call("S", "M", json: Data("{}".utf8), timeout: .seconds(5)) }
        _ = try await console.nextRequest()
        await console.drop()
        await #expect(throws: ConsoleError.connectionLost) { _ = try await call.value }
        #expect(await client.closed() == .connectionLost)
        var iterator = client.events.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }
}

extension FramePipe {
    var isEmptyForTest: Bool { get async { frames.isEmpty } }
}

// MARK: - Transport

/// Reads one HTTP upgrade request on 127.0.0.1 and hands back its headers.
final class UpgradeRecorder: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var request = ""
    private var waiters: [CheckedContinuation<String, Never>] = []

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            self?.read(connection, buffer: Data())
        }
    }

    func start() async -> UInt16 {
        await withCheckedContinuation { (c: CheckedContinuation<UInt16, Never>) in
            // The serial queue runs the handler once at a time; nil-ing it
            // after the first ready keeps the continuation single-use.
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state, let port = listener.port?.rawValue {
                    listener.stateUpdateHandler = nil
                    c.resume(returning: port)
                }
            }
            listener.start(queue: DispatchQueue(label: "upgrade-recorder"))
        }
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            var all = buffer
            if let data { all.append(data) }
            let text = String(decoding: all, as: UTF8.self)
            if text.contains("\r\n\r\n") || complete || error != nil {
                self?.finish(text)
                connection.cancel()
            } else {
                self?.read(connection, buffer: all)
            }
        }
    }

    private func finish(_ text: String) {
        lock.lock()
        request = text
        let ready = waiters
        waiters.removeAll()
        lock.unlock()
        ready.forEach { $0.resume(returning: text) }
    }

    func recorded() async -> String {
        await withCheckedContinuation { c in
            lock.lock()
            if !request.isEmpty {
                let text = request
                lock.unlock()
                c.resume(returning: text)
            } else {
                waiters.append(c)
                lock.unlock()
            }
        }
    }

    func stop() { listener.cancel() }
}

@Suite struct ConsoleTransportTests {
    @Test func upgradeCarriesOriginUserAgentAndCookie() async throws {
        let recorder = try UpgradeRecorder()
        defer { recorder.stop() }
        let port = await recorder.start()
        let transport = URLSessionConsoleTransport(url: URL(string: "ws://127.0.0.1:\(port)/ws")!,
                                                   origin: "https://console.wantastic.app",
                                                   userAgent: "Wantastic/1.0.0 (macOS 14.5; native)",
                                                   sessionToken: "tok-123")
        let request = await recorder.recorded().lowercased()
        await transport.close()
        #expect(request.hasPrefix("get /ws "))
        #expect(request.contains("origin: https://console.wantastic.app"))
        #expect(request.contains("user-agent: wantastic/1.0.0 (macos 14.5; native)"))
        #expect(request.contains("cookie: tenant_session=tok-123"))
        #expect(request.contains("upgrade: websocket"))
    }

    @Test func anonymousUpgradeSendsNoCookie() {
        let request = URLSessionConsoleTransport.request(url: URL(string: "wss://console.wantastic.app/ws")!,
                                                         origin: "https://console.wantastic.app", userAgent: "UA",
                                                         sessionToken: nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Origin") == "https://console.wantastic.app")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "UA")
    }
}

// MARK: - Lenient values

@Suite struct FlexTests {
    private struct Box: Decodable {
        var n: FlexInt64
        var d: FlexDate
    }

    @Test func protojsonAndEncodingJSONBothDecode() throws {
        let protojson = #"{"n":"9007199254740993","d":"2026-12-03T10:15:30.123456789Z"}"#
        let encodingJSON = #"{"n":9007199254740993,"d":{"seconds":1796292930,"nanos":123000000}}"#
        let a = try JSONDecoder().decode(Box.self, from: Data(protojson.utf8))
        let b = try JSONDecoder().decode(Box.self, from: Data(encodingJSON.utf8))
        #expect(a.n.value == 9_007_199_254_740_993)
        #expect(b.n.value == 9_007_199_254_740_993)
        #expect(abs(a.d.date.timeIntervalSince1970 - 1_796_292_930.123) < 0.001)
        #expect(abs(b.d.date.timeIntervalSince1970 - 1_796_292_930.123) < 0.001)
    }

    @Test func secondsAsAStringAndPlainRFC3339() throws {
        let text = #"{"n":"-5","d":{"seconds":"1796292930"}}"#
        let box = try JSONDecoder().decode(Box.self, from: Data(text.utf8))
        #expect(box.n.value == -5)
        #expect(box.d.date.timeIntervalSince1970 == 1_796_292_930)
        #expect(FlexDate.parse("2026-12-03T10:15:30Z") != nil)
        #expect(FlexDate.parse("not a date") == nil)
    }
}
