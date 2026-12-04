import Foundation
import Testing
@testable import WantasticControl

// The wire shape of every op in CONTRACT A.6 and the controller calls that
// send them, beside the cases in TunnelControllerTests.

/// The JSON object a request encodes to.
private func wire(_ r: ProviderRequest) throws -> [String: Any] {
    let body = try JSONEncoder().encode(r)
    return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
}

struct WireCase: Sendable, CustomTestStringConvertible {
    var request: ProviderRequest
    /// The exact JSON keys besides "op".
    var keys: Set<String>
    var testDescription: String { request.op.rawValue }
}

let wireCases: [WireCase] = [
    WireCase(request: .status, keys: []),
    WireCase(request: .connect, keys: []),
    WireCase(request: .disconnect, keys: []),
    WireCase(request: .exitStatus, keys: []),
    WireCase(request: .exitOffer(true), keys: ["enabled"]),
    WireCase(request: .exitJumpTo(ip: "10.0.0.2", waitMs: 5000), keys: ["ip", "wait_ms"]),
    WireCase(request: .exitComeback, keys: []),
    WireCase(request: .localAccess(false), keys: ["enabled"]),
    WireCase(request: .ping(ip: "10.0.0.2", count: 3, intervalMs: 200, timeoutMs: 1000),
             keys: ["ip", "count", "interval_ms", "timeout_ms"]),
    WireCase(request: .accounts, keys: []),
    WireCase(request: .accountsAdd(name: "Work", server: "hub.example"), keys: ["name", "server"]),
    WireCase(request: .accountsUse(id: "b"), keys: ["id"]),
    WireCase(request: .accountsRemove(id: "b"), keys: ["id"]),
    WireCase(request: .accountsRename(id: "b", name: "Office"), keys: ["id", "name"]),
    WireCase(request: .diagnostics, keys: []),
    WireCase(request: .hostMemory, keys: []),
]

@Test func everyOpHasAWireCase() {
    #expect(Set(wireCases.map(\.request.op)) == Set(ProviderOp.allCases))
}

@Test(arguments: wireCases)
func requestWireShape(_ c: WireCase) throws {
    let object = try wire(c.request)
    #expect(object["op"] as? String == c.request.op.rawValue)
    #expect(Set(object.keys).subtracting(["op"]) == c.keys, "only the op's own arguments, snake_case")
    // What the extension decodes is what the app sent.
    let back = try JSONDecoder().decode(ProviderRequest.self, from: JSONEncoder().encode(c.request))
    #expect(back == c.request)
}

@Test func requestArgumentValues() throws {
    #expect(try wire(.exitOffer(true))["enabled"] as? Bool == true)
    #expect(try wire(.localAccess(false))["enabled"] as? Bool == false)
    let ping = try wire(.ping(ip: "10.0.0.2", count: 3, intervalMs: 200, timeoutMs: 1000))
    #expect(ping["ip"] as? String == "10.0.0.2" && ping["count"] as? Int == 3)
    #expect(ping["interval_ms"] as? Int == 200 && ping["timeout_ms"] as? Int == 1000)
    // No ip pings every peer: the key is left out, not sent empty.
    #expect(Set(try wire(.ping(count: 1)).keys) == ["op", "count"])
    // accounts.add without a name or server sends just the op.
    #expect(Set(try wire(.accountsAdd()).keys) == ["op"])
    let rename = try wire(.accountsRename(id: "b", name: "Office"))
    #expect(rename["id"] as? String == "b" && rename["name"] as? String == "Office")
}

@Test func unknownOpIsRejected() {
    let body = Data(#"{"op":"exitnode.teleport"}"#.utf8)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(ProviderRequest.self, from: body) }
}

@Test func exitNodeResponseDecodes() throws {
    let r = try JSONDecoder().decode(ExitNodeResponse.self, from: Data(#"""
        {"ok":true,"notice":"sharing","state":{"supported":true,"offering":true,"client_supported":true,
         "users":[{"ip":"10.0.0.9","hostname":"phone","last_seen":7}],"candidates":null}}
        """#.utf8))
    #expect(r.ok && r.notice == "sharing" && r.state.offering && r.state.users.first?.hostname == "phone")
    #expect(r.state.candidates.isEmpty)
    // A refusal without state still decodes.
    let bare = try JSONDecoder().decode(ExitNodeResponse.self, from: Data(#"{"ok":false,"error":"no"}"#.utf8))
    #expect(!bare.ok && bare.error == "no" && bare.state == ExitNodeStatus())
}

@Test func peerPathClasses() {
    #expect(PeerPath.of(PeerInfo(publicKey: "srv")) == PeerPath.server)
    #expect(PeerPath.of(PeerInfo(endpoint: "1.2.3.4:5", isP2P: true, p2pState: "established")) == PeerPath.direct)
    // Established without an endpoint, or still punching: relayed.
    #expect(PeerPath.of(PeerInfo(isP2P: true, p2pState: "established")) == PeerPath.relay)
    #expect(PeerPath.of(PeerInfo(endpoint: "1.2.3.4:5", isP2P: true, p2pState: "trying")) == PeerPath.relay)
}

@MainActor
private func upController(_ tunnel: FakeTunnel) async -> TunnelController {
    let c = TunnelController(loader: { _ in tunnel }, sleep: { _ in await Task.yield() })
    await c.load()
    return c
}

@MainActor
@Test func controllerCallsSendTheirOps() async throws {
    let tunnel = FakeTunnel(.connected)
    tunnel.fake.replies[.status] = #"{"ok":true,"running":true,"device_running":true}"#
    tunnel.fake.replies[.exitStatus] = #"{"ok":true,"state":{"supported":true,"client_supported":true}}"#
    tunnel.fake.replies[.accounts] = #"{"ok":true,"accounts":[{"id":"a","name":"Home","active":true}]}"#
    tunnel.fake.replies[.accountsAdd] = #"{"ok":true,"accounts":[{"id":"a","name":"Home","active":true},{"id":"b","name":"Work"}],"added":{"id":"b","name":"Work","pending":true,"claim_url":"https://wantastic.app/claim?key=b"}}"#
    tunnel.fake.replies[.accountsRename] = #"{"ok":true,"accounts":[{"id":"a","name":"Home","active":true},{"id":"b","name":"Office"}]}"#
    tunnel.fake.replies[.accountsRemove] = #"{"ok":true,"accounts":[{"id":"a","name":"Home","active":true}]}"#
    tunnel.fake.replies[.exitOffer] = #"{"ok":true,"notice":"now sharing","state":{}}"#
    tunnel.fake.replies[.ping] = #"{"ok":true,"count":1,"results":[{"ip":"10.0.0.2","sent":1,"received":1,"avg_ms":4}]}"#
    let c = await upController(tunnel)

    let es = try await c.exitStatus()
    #expect(es.state.supported && tunnel.fake.requests.last == .exitStatus)

    #expect(try await c.setExitOffer(true) == "now sharing")
    #expect(tunnel.fake.requests.last == .exitOffer(true))

    let pr = try await c.ping(count: 1)
    #expect(pr.results.first?.avgMs == 4)
    #expect(tunnel.fake.requests.last == ProviderRequest(op: .ping, count: 1), "no ip: every peer")

    try await c.listAccounts()
    #expect(tunnel.fake.requests.last == .accounts && c.accounts.map(\.id) == ["a"])

    let added = try await c.addAccount(name: "Work")
    #expect(tunnel.fake.requests.last == .accountsAdd(name: "Work"))
    #expect(added.added?.pending == true && c.accounts.map(\.id) == ["a", "b"])

    try await c.renameAccount(id: "b", name: "Office")
    #expect(tunnel.fake.requests.last == .accountsRename(id: "b", name: "Office"))
    #expect(c.accounts.last?.name == "Office")

    try await c.removeAccount(id: "b")
    #expect(tunnel.fake.requests.last == .accountsRemove(id: "b") && c.accounts.map(\.id) == ["a"])
}

@MainActor
@Test func replyEnvelopeErrors() async throws {
    let tunnel = FakeTunnel(.connected)
    let c = await upController(tunnel)

    // Not JSON at all.
    tunnel.fake.replies[.exitComeback] = "garbage"
    await #expect(throws: ControlError.badReply) { try await c.comeBack() }

    // ok: false without a message still fails, with a generic text.
    tunnel.fake.replies[.exitComeback] = #"{"ok":false}"#
    await #expect(throws: ControlError.refused("failed")) { try await c.comeBack() }

    // A status read that carries an error is refused.
    tunnel.fake.replies[.status] = #"{"ok":false,"error":"device not configured"}"#
    await #expect(throws: ControlError.refused("device not configured")) { try await c.fetchStatus() }

    // A valid envelope whose body is not the op's result type.
    tunnel.fake.replies[.accounts] = #"{"ok":true,"accounts":"nope"}"#
    await #expect(throws: ControlError.badReply) { try await c.listAccounts() }

    // Nothing is sent while the extension is down.
    c.disconnect()
    let sent = tunnel.fake.requests.count
    await #expect(throws: ControlError.tunnelNotRunning) { try await c.exitStatus() }
    await #expect(throws: ControlError.tunnelNotRunning) { try await c.ping(count: 1) }
    #expect(tunnel.fake.requests.count == sent)
}
