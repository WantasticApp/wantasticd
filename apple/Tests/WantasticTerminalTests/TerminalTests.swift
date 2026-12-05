import CryptoKit
import Foundation
import Testing
@testable import WantasticTerminal
import WantasticDevicePages

// A throwaway key made with `ssh-keygen -t ed25519 -N '' -C test@wantastic`
// for these tests only.
private let openSSHKey = """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
QyNTUxOQAAACAN1h8mkyQX6j+5Ekht4lrYy4UsHFgJmDsHPQwoWSDpqgAAAJje1MU73tTF
OwAAAAtzc2gtZWQyNTUxOQAAACAN1h8mkyQX6j+5Ekht4lrYy4UsHFgJmDsHPQwoWSDpqg
AAAEBQnktnDBef/8c+WzIGOeUJ7Ap4TcSDfjcfIsRgMqz6kg3WHyaTJBfqP7kSSG3iWtjL
hSwcWAmYOwc9DChZIOmqAAAADnRlc3RAd2FudGFzdGljAQIDBAUGBw==
-----END OPENSSH PRIVATE KEY-----
"""
private let publicLine = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA3WHyaTJBfqP7kSSG3iWtjLhSwcWAmYOwc9DChZIOmq"
private let fingerprint = "SHA256:Tqb4hW2sXy5TAcwS+g0qQlWrHjtqmGP9Se6crz07QsQ"

@Test func parsesAnUnencryptedEd25519Key() throws {
    let key = try SSHKeys.parseOpenSSHPrivateKey(openSSHKey)
    #expect(SSHKeys.authorizedKeysLine(key.publicKey, comment: "") == publicLine)
    #expect(SSHKeys.authorizedKeysLine(key.publicKey, comment: "me") == publicLine + " me")
}

@Test func fingerprintMatchesSSHKeygen() {
    #expect(SSHKeys.fingerprint(openSSHLine: publicLine + " test@wantastic")?.fingerprint == fingerprint)
    #expect(SSHKeys.fingerprint(openSSHLine: publicLine)?.algorithm == "ssh-ed25519")
    #expect(SSHKeys.fingerprint(openSSHLine: "garbage") == nil)
}

@Test func refusesRSAEncryptedAndJunk() {
    #expect(throws: SSHKeyError.rsa) { try SSHKeys.parseOpenSSHPrivateKey("-----BEGIN RSA PRIVATE KEY-----\nAAAA\n") }
    // The header of a passphrase-protected key (aes256-ctr, bcrypt).
    let encrypted = """
    -----BEGIN OPENSSH PRIVATE KEY-----
    b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABCjhT2Fdi
    -----END OPENSSH PRIVATE KEY-----
    """
    #expect(throws: SSHKeyError.self) { try SSHKeys.parseOpenSSHPrivateKey(encrypted) }
    #expect(throws: SSHKeyError.invalid) { try SSHKeys.parseOpenSSHPrivateKey("hello") }
}

@Test func generatedKeysRoundTripThroughTheStore() {
    let store = MemorySSHSecretStore()
    #expect(store.privateKey() == nil)
    let key = Curve25519.Signing.PrivateKey()
    store.setPrivateKey(key)
    #expect(store.privateKey()?.rawRepresentation == key.rawRepresentation)
    store.setPassword("pw", deviceID: "dev", user: "root")
    #expect(store.password(deviceID: "dev", user: "root") == "pw")
    #expect(store.savedPasswords().first?.user == "root")
}

@Test func knownHostsTrustOnFirstUse() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("hosts.json")
    let store = KnownHostsStore(file: file)
    #expect(store.verdict(deviceID: "d", port: 22, fingerprint: "SHA256:a") == .unknown)
    store.trust(deviceID: "d", port: 22, displayName: "root@d", algorithm: "ssh-ed25519", fingerprint: "SHA256:a")
    #expect(store.verdict(deviceID: "d", port: 22, fingerprint: "SHA256:a") == .match)
    guard case .mismatch(let saved) = store.verdict(deviceID: "d", port: 22, fingerprint: "SHA256:b") else {
        Issue.record("a changed key must be a mismatch")
        return
    }
    #expect(saved.fingerprint == "SHA256:a")
    // Another port is another host.
    #expect(store.verdict(deviceID: "d", port: 2222, fingerprint: "SHA256:a") == .unknown)
    // Saved to the file and read back.
    let reread = KnownHostsStore(file: file)
    #expect(reread.verdict(deviceID: "d", port: 22, fingerprint: "SHA256:a") == .match)
    reread.remove(host: KnownHostsStore.hostKey(deviceID: "d", port: 22))
    #expect(KnownHostsStore(file: file).all.isEmpty)
}

@MainActor
@Test func sessionModelStartsIdleAndBuildsTheCommand() {
    let model = TerminalSessionModel(target: SSHTarget(deviceID: "d", deviceName: "office-gw", address: "10.0.0.2/32",
                                                       port: 2222, user: "admin"),
                                     knownHosts: KnownHostsStore(file: nil), secrets: MemorySSHSecretStore(),
                                     strings: .english)
    #expect(model.state == .idle)
    #expect(model.target.title == "admin@office-gw")
    #expect(model.sshCommand == "ssh -p 2222 admin@10.0.0.2")
    model.setUser("root")
    #expect(model.target.title == "root@office-gw")
}
