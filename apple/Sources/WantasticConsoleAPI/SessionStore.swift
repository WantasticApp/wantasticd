import Foundation
import WantasticKit
import Security

/// The signed-in console session the app keeps: the portal's
/// `tenant_session` cookie value (a bearer credential for the whole
/// account) and when it ends.
public struct StoredSession: Codable, Equatable, Sendable {
    public var token: String
    public var expiresAt: Date?
    public var tenantID: String
    public var email: String

    public init(token: String, expiresAt: Date?, tenantID: String, email: String) {
        self.token = token
        self.expiresAt = expiresAt
        self.tenantID = tenantID
        self.email = email
    }

    public func isExpired(now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }
}

/// Where the session token and the login fingerprint are kept. The app
/// uses the Keychain; tests use `MemoryTokenStore`.
public protocol ConsoleTokenStore: Sendable {
    func load() -> StoredSession?
    func save(_ session: StoredSession) throws
    func clear()
    /// A random value made once and kept: `TenantLogin`'s `fingerprint`.
    func fingerprint() -> String
}

public final class MemoryTokenStore: ConsoleTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var session: StoredSession?
    private let print: String

    public init(session: StoredSession? = nil, fingerprint: String = UUID().uuidString) {
        self.session = session
        print = fingerprint
    }

    public func load() -> StoredSession? { lock.withLock { session } }
    public func save(_ session: StoredSession) throws { lock.withLock { self.session = session } }
    public func clear() { lock.withLock { session = nil } }
    public func fingerprint() -> String { print }
}

/// The Keychain: service `app.wantastic.mac.console`, never synced; in the
/// data protection keychain (the signed app) readable after first unlock,
/// this device only. Never in UserDefaults, logs or
/// the response cache.
public final class KeychainTokenStore: ConsoleTokenStore, @unchecked Sendable {
    public static let service = AppIdentity.keychainService
    private let service: String
    private let lock = NSLock()

    public init(service: String = KeychainTokenStore.service) {
        self.service = service
    }

    public func load() -> StoredSession? {
        guard let data = read("session") else { return nil }
        return try? JSONDecoder().decode(StoredSession.self, from: data)
    }

    public func save(_ session: StoredSession) throws {
        let data = try JSONEncoder().encode(session)
        let status = write("session", data)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    public func clear() {
        delete("session")
    }

    public func fingerprint() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let data = read("fingerprint"), let text = String(data: data, encoding: .utf8), !text.isEmpty {
            return text
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let text = "mac-" + bytes.map { String(format: "%02x", $0) }.joined()
        _ = write("fingerprint", Data(text.utf8))
        return text
    }

    // MARK: Keychain

    /// The data protection keychain first; the file keychain when this
    /// process may not use it (no application identifier, e.g. an unsigned
    /// tool).
    private func base(_ account: String, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    private func read(_ account: String) -> Data? {
        for dataProtection in [true, false] {
            var query = base(account, dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data { return data }
            if status != errSecMissingEntitlement && status != errSecItemNotFound { return nil }
        }
        return nil
    }

    private func write(_ account: String, _ data: Data) -> OSStatus {
        var status = errSecMissingEntitlement
        for dataProtection in [true, false] {
            let query = base(account, dataProtection: dataProtection)
            SecItemDelete(query as CFDictionary)
            var add = query
            add[kSecValueData as String] = data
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

    private func delete(_ account: String) {
        for dataProtection in [true, false] {
            SecItemDelete(base(account, dataProtection: dataProtection) as CFDictionary)
        }
    }
}
