import CryptoKit
import Foundation

/// The console channel's frame cipher: AES-256-GCM under a key derived with
/// HKDF-SHA256 from the X25519 shared secret (salt `wantastic-ws-session-v1`,
/// info `ws-session:<session id>`).
///
/// A sealed frame is `base64(counter u64 BE ‖ nonce(12) ‖ ciphertext ‖ tag)`,
/// where the nonce is the counter followed by 4 random bytes. Counters only
/// grow; a frame whose counter is not above the last one received is refused.
/// Same format as the hub (`internal/crypto/session_keys.go`), the web console
/// and the Android app.
public struct SessionCipher: Sendable {
    public enum Failure: Error, Equatable {
        case malformed
        case replayed
        case authentication
    }

    static let salt = Data("wantastic-ws-session-v1".utf8)
    static let minimumFrame = 8 + 12 + 16

    private let key: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0

    /// Derives the session key from an X25519 shared secret.
    public init(sharedSecret: SharedSecret, sessionID: String) {
        key = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Self.salt,
            sharedInfo: Data("ws-session:\(sessionID)".utf8),
            outputByteCount: 32
        )
    }

    /// Uses an already derived 32-byte key (tests and test vectors).
    public init(key: SymmetricKey) {
        self.key = key
    }

    /// Seals one frame and returns it base64-encoded.
    public mutating func seal(_ plaintext: Data) throws -> String {
        sendCounter += 1
        var nonceBytes = Data(count: 12)
        nonceBytes.replaceSubrange(0..<8, with: sendCounter.bigEndianBytes)
        var tail = [UInt8](repeating: 0, count: 4)
        guard SecRandomCopyBytes(kSecRandomDefault, tail.count, &tail) == errSecSuccess else {
            throw Failure.malformed
        }
        nonceBytes.replaceSubrange(8..<12, with: tail)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce(data: nonceBytes))
        var frame = Data(sendCounter.bigEndianBytes)
        frame.append(nonceBytes)
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame.base64EncodedString()
    }

    /// Opens one base64 frame, refusing replays and tampered frames.
    public mutating func open(_ base64: String) throws -> Data {
        guard let frame = Data(base64Encoded: base64), frame.count >= Self.minimumFrame else {
            throw Failure.malformed
        }
        let counter = frame.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        if counter <= receiveCounter && receiveCounter > 0 {
            throw Failure.replayed
        }
        let nonce = frame.subdata(in: 8..<20)
        let body = frame.subdata(in: 20..<(frame.count - 16))
        let tag = frame.suffix(16)
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: body, tag: tag)
            let plaintext = try AES.GCM.open(box, using: key)
            receiveCounter = counter
            return plaintext
        } catch {
            throw Failure.authentication
        }
    }
}

extension UInt64 {
    var bigEndianBytes: [UInt8] {
        withUnsafeBytes(of: self.bigEndian, Array.init)
    }
}
