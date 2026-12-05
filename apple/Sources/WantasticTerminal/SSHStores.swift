import CryptoKit
import Foundation
import Security

/// Trust on first use for SSH host keys (MAC_MAIN_WINDOW.md section 7.2):
/// one saved key per {device, port}, in a file (a public key, not a
/// secret). Never auto-accepted; a changed key blocks the connection.
public final class KnownHostsStore: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public var id: String { host }
        /// "deviceID|port".
        public var host: String
        public var displayName: String
        public var algorithm: String
        public var fingerprint: String
        public var firstSeen: Date
    }

    public enum Verdict: Equatable, Sendable {
        case unknown
        case match
        case mismatch(saved: Entry)
    }

    private let file: URL?
    private let lock = NSLock()
    private var entries: [String: Entry]

    /// `file` nil: in memory only (tests, fixtures).
    public init(file: URL?) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let list = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = Dictionary(list.map { ($0.host, $0) }, uniquingKeysWith: { a, _ in a })
        } else {
            entries = [:]
        }
    }

    public static func hostKey(deviceID: String, port: Int) -> String { "\(deviceID)|\(port)" }

    public func verdict(deviceID: String, port: Int, fingerprint: String) -> Verdict {
        lock.withLock {
            guard let saved = entries[Self.hostKey(deviceID: deviceID, port: port)] else { return .unknown }
            return saved.fingerprint == fingerprint ? .match : .mismatch(saved: saved)
        }
    }

    public func trust(deviceID: String, port: Int, displayName: String, algorithm: String, fingerprint: String,
                      now: Date = Date()) {
        lock.withLock {
            let key = Self.hostKey(deviceID: deviceID, port: port)
            entries[key] = Entry(host: key, displayName: displayName, algorithm: algorithm, fingerprint: fingerprint,
                                 firstSeen: now)
            save()
        }
    }

    public func remove(host: String) {
        lock.withLock {
            entries[host] = nil
            save()
        }
    }

    public var all: [Entry] {
        lock.withLock { entries.values.sorted { $0.displayName < $1.displayName } }
    }

    private func save() {
        guard let file else { return }
        let list = entries.values.sorted { $0.host < $1.host }
        if let data = try? JSONEncoder().encode(list) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }
}

/// Where SSH secrets live: only in the Keychain, this device only, never
/// synchronised, never in defaults, files or logs (section 7.2).
public protocol SSHSecretStore: Sendable {
    func password(deviceID: String, user: String) -> String?
    func setPassword(_ password: String?, deviceID: String, user: String)
    func privateKey() -> Curve25519.Signing.PrivateKey?
    func setPrivateKey(_ key: Curve25519.Signing.PrivateKey?)
    /// The saved passwords (device id, user), for Settings › Privacy.
    func savedPasswords() -> [(deviceID: String, user: String)]
}

public struct KeychainSSHSecretStore: SSHSecretStore {
    static let keyService = "app.wantastic.ssh.key"
    static let keyAccount = "ed25519"

    public init() {}

    public func password(deviceID: String, user: String) -> String? {
        var query = passwordQuery(deviceID: deviceID, user: user)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setPassword(_ password: String?, deviceID: String, user: String) {
        let query = passwordQuery(deviceID: deviceID, user: user)
        SecItemDelete(query as CFDictionary)
        guard let password, !password.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = "Wantastic SSH (\(user))"
        SecItemAdd(add as CFDictionary, nil)
    }

    public func privateKey() -> Curve25519.Signing.PrivateKey? {
        var query = keyQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
    }

    public func setPrivateKey(_ key: Curve25519.Signing.PrivateKey?) {
        let query = keyQuery()
        SecItemDelete(query as CFDictionary)
        guard let key else { return }
        var add = query
        add[kSecValueData as String] = key.rawRepresentation
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = "Wantastic SSH key"
        SecItemAdd(add as CFDictionary, nil)
    }

    public func savedPasswords() -> [(deviceID: String, user: String)] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrProtocol as String: kSecAttrProtocolSSH,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            guard let server = item[kSecAttrServer as String] as? String, server.hasPrefix(Self.serverPrefix),
                  let user = item[kSecAttrAccount as String] as? String else { return nil }
            return (String(server.dropFirst(Self.serverPrefix.count)), user)
        }
    }

    static let serverPrefix = "wantastic-device:"

    private func passwordQuery(deviceID: String, user: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: Self.serverPrefix + deviceID,
            kSecAttrProtocol as String: kSecAttrProtocolSSH,
            kSecAttrAccount as String: user,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private func keyQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keyService,
            kSecAttrAccount as String: Self.keyAccount,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

/// In memory (tests and UI fixtures: never the Keychain).
public final class MemorySSHSecretStore: SSHSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var passwords: [String: String] = [:]
    private var key: Curve25519.Signing.PrivateKey?

    public init() {}

    public func password(deviceID: String, user: String) -> String? {
        lock.withLock { passwords["\(deviceID)|\(user)"] }
    }

    public func setPassword(_ password: String?, deviceID: String, user: String) {
        lock.withLock { passwords["\(deviceID)|\(user)"] = password }
    }

    public func privateKey() -> Curve25519.Signing.PrivateKey? { lock.withLock { key } }
    public func setPrivateKey(_ key: Curve25519.Signing.PrivateKey?) { lock.withLock { self.key = key } }

    public func savedPasswords() -> [(deviceID: String, user: String)] {
        lock.withLock {
            passwords.keys.compactMap { k in
                let parts = k.split(separator: "|", maxSplits: 1).map(String.init)
                return parts.count == 2 ? (parts[0], parts[1]) : nil
            }
        }
    }
}

/// The last user name per device: not a secret, kept in the defaults.
public struct SSHUserMemory: Sendable {
    let defaults: UserDefaults?

    public init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
    }

    public func user(for deviceID: String) -> String? {
        defaults?.string(forKey: "ssh.user." + deviceID)
    }

    public func remember(_ user: String, for deviceID: String) {
        defaults?.set(user, forKey: "ssh.user." + deviceID)
    }
}
