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
    /// False when the Keychain refused the item (the caller says so).
    @discardableResult func setPassword(_ password: String?, deviceID: String, user: String) -> Bool
    func privateKey() -> Curve25519.Signing.PrivateKey?
    @discardableResult func setPrivateKey(_ key: Curve25519.Signing.PrivateKey?) -> Bool
    /// The saved passwords (device id, user), for Settings › Privacy.
    func savedPasswords() -> [(deviceID: String, user: String)]
}

/// The Keychain refused to save an SSH secret.
public struct SSHSecretSaveError: Error, Equatable {
    public let status: OSStatus
}

/// The data protection keychain (kSecUseDataProtectionKeychain), where
/// "this device only, after first unlock" is enforced and no ACL prompt
/// appears. A process without a keychain-access-group entitlement (an
/// unsigned tool, `swift test`) gets errSecMissingEntitlement there and
/// falls back to the file keychain. Items saved by earlier builds in the
/// file keychain are read once and moved over.
public struct KeychainSSHSecretStore: SSHSecretStore {
    static let keyService = "app.wantastic.ssh.key"
    static let keyAccount = "ed25519"

    public init() {}

    public func password(deviceID: String, user: String) -> String? {
        read(passwordQuery(deviceID: deviceID, user: user), label: "Wantastic SSH (\(user))")
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    @discardableResult
    public func setPassword(_ password: String?, deviceID: String, user: String) -> Bool {
        let query = passwordQuery(deviceID: deviceID, user: user)
        delete(query)
        guard let password, !password.isEmpty else { return true }
        return write(query, Data(password.utf8), label: "Wantastic SSH (\(user))") == errSecSuccess
    }

    public func privateKey() -> Curve25519.Signing.PrivateKey? {
        read(keyQuery(), label: "Wantastic SSH key").flatMap { try? Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
    }

    @discardableResult
    public func setPrivateKey(_ key: Curve25519.Signing.PrivateKey?) -> Bool {
        let query = keyQuery()
        delete(query)
        guard let key else { return true }
        return write(query, key.rawRepresentation, label: "Wantastic SSH key") == errSecSuccess
    }

    public func savedPasswords() -> [(deviceID: String, user: String)] {
        var seen = Set<String>()
        var out: [(deviceID: String, user: String)] = []
        for dataProtection in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrProtocol as String: kSecAttrProtocolSSH,
                kSecAttrSynchronizable as String: false,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let items = result as? [[String: Any]] else { continue }
            for item in items {
                guard let server = item[kSecAttrServer as String] as? String, server.hasPrefix(Self.serverPrefix),
                      let user = item[kSecAttrAccount as String] as? String else { continue }
                let id = String(server.dropFirst(Self.serverPrefix.count))
                if seen.insert(id + "|" + user).inserted { out.append((id, user)) }
            }
        }
        return out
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

    // MARK: Keychain

    private func scoped(_ query: [String: Any], dataProtection: Bool) -> [String: Any] {
        var q = query
        if dataProtection { q[kSecUseDataProtectionKeychain as String] = true }
        return q
    }

    /// The data protection keychain first; an item only the file keychain
    /// holds (an earlier build's) moves over on this read.
    private func read(_ query: [String: Any], label: String) -> Data? {
        var dataProtectionUsable = true
        for dataProtection in [true, false] {
            var q = scoped(query, dataProtection: dataProtection)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data {
                if !dataProtection && dataProtectionUsable && move(query, data, label: label) {
                    SecItemDelete(scoped(query, dataProtection: false) as CFDictionary)
                }
                return data
            }
            if dataProtection && status == errSecMissingEntitlement { dataProtectionUsable = false }
            if status != errSecMissingEntitlement && status != errSecItemNotFound { return nil }
        }
        return nil
    }

    private func move(_ query: [String: Any], _ data: Data, label: String) -> Bool {
        var add = scoped(query, dataProtection: true)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = label
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    private func delete(_ query: [String: Any]) {
        for dataProtection in [true, false] {
            SecItemDelete(scoped(query, dataProtection: dataProtection) as CFDictionary)
        }
    }

    /// Saves in the data protection keychain, else (no entitlement) the file
    /// keychain; returns the status of the last try.
    private func write(_ query: [String: Any], _ data: Data, label: String) -> OSStatus {
        var status = errSecMissingEntitlement
        for dataProtection in [true, false] {
            var add = scoped(query, dataProtection: dataProtection)
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = label
            // Honoured by the data protection keychain only; the file
            // keychain can refuse the attribute (errSecParam).
            if dataProtection {
                add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            status = SecItemAdd(add as CFDictionary, nil)
            if status != errSecMissingEntitlement { return status }
        }
        return status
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

    @discardableResult
    public func setPassword(_ password: String?, deviceID: String, user: String) -> Bool {
        lock.withLock { passwords["\(deviceID)|\(user)"] = password }
        return true
    }

    public func privateKey() -> Curve25519.Signing.PrivateKey? { lock.withLock { key } }
    @discardableResult
    public func setPrivateKey(_ key: Curve25519.Signing.PrivateKey?) -> Bool {
        lock.withLock { self.key = key }
        return true
    }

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
