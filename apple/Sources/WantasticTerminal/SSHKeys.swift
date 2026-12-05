import CryptoKit
import Foundation

/// SSH keys for the built-in terminal (MAC_MAIN_WINDOW.md section 7.2):
/// Ed25519 only, as swift-nio-ssh offers. RSA is refused with an
/// explanation; passphrase-protected keys are refused for now.
public enum SSHKeyError: Error, Equatable, Sendable {
    case rsa
    case encrypted
    case invalid
}

public enum SSHKeys {
    static let magic = Array("openssh-key-v1\0".utf8)

    /// The 32-byte Ed25519 seed from an OpenSSH private key file
    /// (`-----BEGIN OPENSSH PRIVATE KEY-----`), unencrypted.
    public static func parseOpenSSHPrivateKey(_ text: String) throws -> Curve25519.Signing.PrivateKey {
        if text.contains("BEGIN RSA PRIVATE KEY") { throw SSHKeyError.rsa }
        guard let begin = text.range(of: "-----BEGIN OPENSSH PRIVATE KEY-----"),
              let end = text.range(of: "-----END OPENSSH PRIVATE KEY-----", range: begin.upperBound..<text.endIndex)
        else { throw SSHKeyError.invalid }
        let body = text[begin.upperBound..<end.lowerBound].filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: String(body)) else { throw SSHKeyError.invalid }
        var r = SSHReader(Array(data))
        guard r.take(magic.count) == magic else { throw SSHKeyError.invalid }
        guard let cipher = r.string(), let kdf = r.string(), r.bytes() != nil else { throw SSHKeyError.invalid }
        if cipher != "none" || kdf != "none" { throw SSHKeyError.encrypted }
        guard let count = r.uint32(), count == 1, let publicBlob = r.bytes() else { throw SSHKeyError.invalid }
        var pub = SSHReader(publicBlob)
        let type = pub.string()
        if type == "ssh-rsa" { throw SSHKeyError.rsa }
        guard type == "ssh-ed25519", let section = r.bytes() else { throw SSHKeyError.invalid }
        var s = SSHReader(section)
        guard let check1 = s.uint32(), let check2 = s.uint32(), check1 == check2 else { throw SSHKeyError.invalid }
        guard s.string() == "ssh-ed25519", let publicKey = s.bytes(), publicKey.count == 32,
              let privateKey = s.bytes(), privateKey.count == 64 else { throw SSHKeyError.invalid }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey.prefix(32))
        guard Array(key.publicKey.rawRepresentation) == publicKey else { throw SSHKeyError.invalid }
        return key
    }

    /// The `authorized_keys` line: "ssh-ed25519 AAAA… comment".
    public static func authorizedKeysLine(_ key: Curve25519.Signing.PublicKey, comment: String) -> String {
        var blob: [UInt8] = []
        SSHWriter.string(Array("ssh-ed25519".utf8), into: &blob)
        SSHWriter.string(Array(key.rawRepresentation), into: &blob)
        let line = "ssh-ed25519 " + Data(blob).base64EncodedString()
        return comment.isEmpty ? line : line + " " + comment
    }

    /// OpenSSH's fingerprint of a public key blob: "SHA256:" + unpadded base64.
    public static func fingerprint(blob: [UInt8]) -> String {
        let digest = SHA256.hash(data: Data(blob))
        let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:" + b64
    }

    /// The fingerprint and algorithm from an OpenSSH public key line
    /// ("ssh-ed25519 AAAA…").
    public static func fingerprint(openSSHLine line: String) -> (algorithm: String, fingerprint: String)? {
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return nil }
        return (String(parts[0]), fingerprint(blob: Array(blob)))
    }
}

/// Reads the SSH wire format (RFC 4251 section 5).
struct SSHReader {
    private let data: [UInt8]
    private var offset = 0

    init(_ data: [UInt8]) { self.data = data }

    mutating func take(_ n: Int) -> [UInt8]? {
        guard n >= 0, offset + n <= data.count else { return nil }
        defer { offset += n }
        return Array(data[offset..<offset + n])
    }

    mutating func uint32() -> UInt32? {
        guard let b = take(4) else { return nil }
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    mutating func bytes() -> [UInt8]? {
        guard let n = uint32(), n <= 1 << 20 else { return nil }
        return take(Int(n))
    }

    mutating func string() -> String? {
        bytes().map { String(decoding: $0, as: UTF8.self) }
    }
}

enum SSHWriter {
    static func string(_ value: [UInt8], into out: inout [UInt8]) {
        let n = UInt32(value.count)
        out += [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]
        out += value
    }
}
