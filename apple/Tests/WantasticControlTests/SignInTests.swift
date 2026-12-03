import CryptoKit
import Foundation
import Testing
@testable import WantasticControl

// First-run sign-in: the claim key and link as the daemon makes them, and the
// claim.wait / config.from_claim loop against a fake core.

@Test func claimURLMatchesGo() {
    // auth.BuildClaimURL: url.QueryEscape encodes + / = and a space as "+".
    let link = SignIn.claimURL(server: "console.wantastic.app/", publicKey: " ab+c/d= ", hostname: "office gw.local")
    #expect(link == "https://console.wantastic.app/#desktop?claim_public_key=ab%2Bc%2Fd%3D"
        + "&wantastic_server=https%3A%2F%2Fconsole.wantastic.app&hostname=office+gw")
    #expect(SignIn.claimURL(server: "", publicKey: "k", hostname: "localhost")
        == "https://console.wantastic.app/#desktop?claim_public_key=k&wantastic_server=https%3A%2F%2Fconsole.wantastic.app")
}

@Test func serverAndHostnameNormalize() {
    #expect(SignIn.normalizeServerURL("") == "https://console.wantastic.app")
    #expect(SignIn.normalizeServerURL(" http://Hub.example:8443/path/ ") == "http://Hub.example:8443")
    #expect(SignIn.claimHostname("Kimos-Mac.LAN") == "Kimos-Mac")
    #expect(SignIn.claimHostname("OpenWrt") == "")
    #expect(SignIn.claimHostname(String(repeating: "é", count: 40)).utf8.count == 64)
}

@Test func keyPairIsAClampedX25519Pair() throws {
    let pair = SignIn.generateKeyPair()
    let priv = try #require(Data(base64Encoded: pair.privateKey))
    #expect(priv.count == 32 && priv[0] & 7 == 0 && priv[31] & 0x80 == 0 && priv[31] & 0x40 != 0)
    let derived = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: priv).publicKey.rawRepresentation
    #expect(derived.base64EncodedString() == pair.publicKey)
    #expect(SignIn.generateKeyPair().privateKey != pair.privateKey)
}

@Test func keyFileIsKeptPrivateAndReused() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("signin-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(!SignIn.isSignedIn(stateDir: dir))
    let first = try SignIn.loadOrCreateKey(stateDir: dir, hostname: "mac.local")
    let path = dir.appendingPathComponent(SignIn.keyFileName).path
    let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)
    #expect(first.claimURL.hasSuffix("&hostname=mac") && first.serverURL == "https://console.wantastic.app")
    // The daemon's field names.
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
    #expect(Set(object?.keys.map { $0 } ?? []) == ["private_key", "public_key", "server_url", "claim_url", "created_at"])
    #expect(!first.description.contains(first.privateKey))

    let again = try SignIn.loadOrCreateKey(stateDir: dir, server: "hub.example", hostname: "mac.local")
    #expect(again.privateKey == first.privateKey && again.publicKey == first.publicKey)
    #expect(again.serverURL == "https://hub.example" && again.claimURL.hasPrefix("https://hub.example/#desktop?"))

    try Data("{}".utf8).write(to: dir.appendingPathComponent(SignIn.configFileName))
    #expect(SignIn.isSignedIn(stateDir: dir))
}

@Test(arguments: ["{\"private_key\": \"abc", #"{"private_key":"","public_key":"","server_url":"","claim_url":"","created_at":""}"#])
func unreadableKeyFileIsSetAsideAndReplaced(_ content: String) throws {
    // A cut-off write or a file without keys must not leave a Mac that is
    // not signed in without any way to sign in.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("signin-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let path = dir.appendingPathComponent(SignIn.keyFileName)
    try Data(content.utf8).write(to: path)

    let key = try SignIn.loadOrCreateKey(stateDir: dir, hostname: "mac.local")
    let priv = try #require(Data(base64Encoded: key.privateKey))
    let derived = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: priv).publicKey.rawRepresentation
    #expect(derived.base64EncodedString() == key.publicKey && key.claimURL.contains("claim_public_key="))
    let mode = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)
    #expect(try String(contentsOfFile: path.path + SignIn.badKeySuffix, encoding: .utf8) == content)
    // The new key is the one kept from now on.
    #expect(try SignIn.loadOrCreateKey(stateDir: dir, hostname: "mac.local").privateKey == key.privateKey)
    // No temporary files left behind.
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    #expect(names == [SignIn.keyFileName, SignIn.keyFileName + SignIn.badKeySuffix])
}

/// A core answering the claim ops from a script; it records each request.
final class FakeCore: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String]
    private(set) var requests: [[String: Any]] = []

    init(_ replies: [String]) { self.replies = replies }

    func request(_ json: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        requests.append((try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:])
        return replies.isEmpty ? nil : replies.removeFirst()
    }

    var ops: [String] { requests.map { $0["op"] as? String ?? "" } }
}

private let testKey = ClaimKey(privateKey: "PRIV", publicKey: "PUB", serverURL: "https://console.wantastic.app",
                               claimURL: "", createdAt: "")

@Test func waiterAsksUntilClaimedThenBuildsTheConfig() throws {
    let core = FakeCore([
        #"{"ok":false,"error":"dial tcp: no route"}"#,
        #"{"ok":true,"claimed":false}"#,
        #"{"ok":true,"claimed":true,"claim":{"claimed":true,"address":"10.6.0.2/32"}}"#,
        #"{"ok":true,"config":{"server":"https://console.wantastic.app","device":{"address":"10.6.0.2/32"}}}"#,
    ])
    let pauses = Pauses()
    var errors: [String] = []
    let waiter = ClaimWaiter(key: testKey, stateDir: "/group", request: core.request, timeoutS: 90,
                             retryDelay: 10, pause: { pauses.add($0) })
    let config = waiter.run { errors.append($0) }
    #expect(core.ops == ["claim.wait", "claim.wait", "claim.wait", "config.from_claim"])
    let wait = core.requests[0]
    #expect(wait["public_key"] as? String == "PUB" && wait["timeout_s"] as? Int == 90 && wait["state_dir"] as? String == "/group")
    #expect(wait["private_key"] == nil, "the private key only goes to config.from_claim")
    let build = core.requests[3]
    #expect(build["private_key"] as? String == "PRIV" && (build["claim"] as? [String: Any])?["address"] as? String == "10.6.0.2/32")
    #expect(errors == ["dial tcp: no route"])
    // A failed ask and a quick "not yet" each wait for the next poll.
    #expect(pauses.all == [10, 10])
    let object = try JSONSerialization.jsonObject(with: Data(try #require(config).utf8)) as? [String: Any]
    #expect((object?["device"] as? [String: Any])?["address"] as? String == "10.6.0.2/32")
}

@Test func waiterStopsWhenCancelled() {
    let core = FakeCore([#"{"ok":true,"claimed":false}"#])
    let box = WaiterBox()
    let waiter = ClaimWaiter(key: testKey, stateDir: "/group", request: core.request, pause: { _ in box.waiter?.cancel() })
    box.waiter = waiter
    #expect(waiter.run() == nil && core.ops == ["claim.wait"])
}

final class Pauses: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []
    func add(_ v: TimeInterval) { lock.lock(); values.append(v); lock.unlock() }
    var all: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return values }
}

final class WaiterBox: @unchecked Sendable {
    var waiter: ClaimWaiter?
}
