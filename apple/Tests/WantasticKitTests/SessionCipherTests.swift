import CryptoKit
import Foundation
import Testing
@testable import WantasticKit

/// Produced by the hub's Go cipher (`NewSessionCipher` with a shared secret of
/// bytes 1...32 and session id `session-abc`), so this checks the Swift side
/// against the server, not only against itself.
private let hubKey = Data(base64Encoded: "EjtLYQ+SYxGXMMN15ZOA4JU0RBU9Nklbpo0DvNeML04=")!
private let hubFrame = "AAAAAAAAAAEAAAAAAAAAAU6WMK67AmoTepBfpXk0uk08ig5aifO8Hcmns7oZufMdSHh2EwV5EIbLC+172iwfAQSqIbFxIrDmBbA2Ph6PF1+yBRfiuMDG"

@Suite struct SessionCipherTests {
    @Test func opensAFrameSealedByTheHub() throws {
        var cipher = SessionCipher(key: SymmetricKey(data: hubKey))
        let plain = try cipher.open(hubFrame)
        #expect(String(decoding: plain, as: UTF8.self) == #"{"id":"1","type":"response","response":{"ok":true}}"#)
    }

    @Test func derivesTheHubsKeyFromTheSharedSecret() throws {
        // HKDF-SHA256 with the channel's salt and info gives the hub's key.
        let secret = SymmetricKey(data: Data((1...32).map { UInt8($0) }))
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: secret,
            salt: SessionCipher.salt,
            info: Data("ws-session:session-abc".utf8),
            outputByteCount: 32
        )
        #expect(derived.withUnsafeBytes { Data($0) } == hubKey)
    }

    @Test func roundTripsAndRefusesReplays() throws {
        let key = SymmetricKey(size: .bits256)
        var sender = SessionCipher(key: key)
        var receiver = SessionCipher(key: key)
        let first = try sender.seal(Data("one".utf8))
        let second = try sender.seal(Data("two".utf8))
        #expect(try receiver.open(first) == Data("one".utf8))
        #expect(try receiver.open(second) == Data("two".utf8))
        #expect(throws: SessionCipher.Failure.replayed) { try receiver.open(first) }
    }

    @Test func refusesTamperedAndShortFrames() throws {
        var cipher = SessionCipher(key: SymmetricKey(data: hubKey))
        var bytes = Data(base64Encoded: hubFrame)!
        bytes[bytes.count - 1] ^= 0x01
        #expect(throws: SessionCipher.Failure.authentication) { try cipher.open(bytes.base64EncodedString()) }
        #expect(throws: SessionCipher.Failure.malformed) { try cipher.open("AAAA") }
    }
}
