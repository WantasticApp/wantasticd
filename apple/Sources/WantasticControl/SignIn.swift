import CryptoKit
import Foundation

// First-run sign-in, as the daemon does it on a desktop that is not signed in
// (cmd/wantasticd main.go: loadOrCreateClaimKey, runWaitClaim): a WireGuard
// key pair kept in device-claim-key.json, the claim link the tray's "Log in"
// opens and shows as a QR code, a wait for the console to approve the key
// and the account configuration built from the claim. The waiting and the
// configuration are the Go core's sessionless ops claim.wait and
// config.from_claim (docs/embed-core-contract.md §9), so the app needs no
// running tunnel to sign in.

/// The device's claim key: the daemon's device-claim-key.json, field for
/// field. It lives in the App Group container next to the core's state.
public struct ClaimKey: Codable, Equatable, Sendable {
    public var privateKey: String
    public var publicKey: String
    public var serverURL: String
    public var claimURL: String
    public var createdAt: String

    enum CodingKeys: String, CodingKey {
        case privateKey = "private_key", publicKey = "public_key", serverURL = "server_url"
        case claimURL = "claim_url", createdAt = "created_at"
    }

    public init(privateKey: String, publicKey: String, serverURL: String, claimURL: String, createdAt: String) {
        self.privateKey = privateKey
        self.publicKey = publicKey
        self.serverURL = serverURL
        self.claimURL = claimURL
        self.createdAt = createdAt
    }

    /// What the tray shows while the key waits for its claim.
    public var claimStatus: ClaimStatus { ClaimStatus(url: claimURL, publicKey: publicKey) }
}

extension ClaimKey: CustomStringConvertible {
    /// Never the private key.
    public var description: String { "ClaimKey(public_key: \(publicKey), server: \(serverURL))" }
}

public enum SignIn {
    /// The Wantastic server when none is configured (auth.DefaultOAuth2Domain).
    public static let defaultServer = "https://console.wantastic.app"
    /// The claim key's file in the state directory.
    public static let keyFileName = "device-claim-key.json"
    /// The active account's configuration the core keeps in the state
    /// directory (internal/embedcore configFileName). Present once signed in.
    public static let configFileName = "config.conf"

    /// Whether the core has an account configuration in stateDir.
    public static func isSignedIn(stateDir: URL) -> Bool {
        let path = stateDir.appendingPathComponent(configFileName).path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
        return ((attrs[.size] as? NSNumber)?.intValue ?? 0) > 0
    }

    /// A key file that cannot be read as a key is moved aside under this
    /// suffix and a new key is made.
    public static let badKeySuffix = ".bad"

    /// Reads the claim key in stateDir, or creates and saves one. As the
    /// daemon does, an existing key is kept (so a claim already approved in
    /// the console still applies after a relaunch) and its server and claim
    /// link are refreshed. A key file that is not a key (a cut-off write,
    /// empty keys) is moved aside to device-claim-key.json.bad and replaced,
    /// so the Mac can still sign in; only a failed write throws.
    public static func loadOrCreateKey(stateDir: URL, server: String = defaultServer,
                                       hostname: String = localHostname(), now: Date = Date()) throws -> ClaimKey {
        let url = stateDir.appendingPathComponent(keyFileName)
        let base = normalizeServerURL(server)
        var key: ClaimKey
        if let existing = readKey(at: url) {
            key = existing
        } else {
            let pair = generateKeyPair()
            let stamp = ISO8601DateFormatter()
            stamp.formatOptions = [.withInternetDateTime]
            key = ClaimKey(privateKey: pair.privateKey, publicKey: pair.publicKey, serverURL: base,
                           claimURL: "", createdAt: stamp.string(from: now))
        }
        key.serverURL = base
        key.claimURL = claimURL(server: base, publicKey: key.publicKey, hostname: hostname)
        try save(key, to: url)
        return key
    }

    /// The key in the file at url; nil when there is no file, or when it is
    /// not a usable key, which is then moved aside.
    private static func readKey(at url: URL) -> ClaimKey? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let key = try? JSONDecoder().decode(ClaimKey.self, from: data),
           !key.privateKey.isEmpty, !key.publicKey.isEmpty {
            return key
        }
        let aside = url.path + badKeySuffix
        _ = unlink(aside)
        _ = rename(url.path, aside)
        return nil
    }

    /// Writes the key file atomically, private from the first byte: the
    /// data goes to a new file created with mode 0600 (never the umask's
    /// 0644), which is then renamed over the key file.
    private static func save(_ key: ClaimKey, to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try enc.encode(key)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let tmp = url.path + ".tmp-" + UUID().uuidString
        let fd = open(tmp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        var failure: Error?
        data.withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let n = write(fd, buf.baseAddress! + off, buf.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = posixError()
                    return
                }
                off += n
            }
        }
        if failure == nil, fsync(fd) != 0 { failure = posixError() }
        if close(fd) != 0, failure == nil { failure = posixError() }
        if failure == nil, rename(tmp, url.path) != 0 { failure = posixError() }
        if let failure {
            _ = unlink(tmp)
            throw failure
        }
    }

    private static func posixError() -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    /// A WireGuard key pair, base64: a clamped X25519 private key and its
    /// public key (the daemon's generateWireGuardKeyPair).
    public static func generateKeyPair() -> (privateKey: String, publicKey: String) {
        var bytes = Array(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
        bytes[0] &= 248
        bytes[31] = (bytes[31] & 127) | 64
        // 32 bytes is always a valid X25519 representation.
        let priv = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes)
        return (Data(bytes).base64EncodedString(), priv.publicKey.rawRepresentation.base64EncodedString())
    }

    /// scheme://host of a server URL or bare domain; empty means the
    /// default server (auth.NormalizeServerURL).
    public static func normalizeServerURL(_ server: String) -> String {
        var base = server.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if base.isEmpty { return defaultServer }
        let lower = base.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") { base = "https://" + base }
        if let c = URLComponents(string: base), let scheme = c.scheme, let host = c.host, !host.isEmpty {
            return scheme + "://" + host + (c.port.map { ":\($0)" } ?? "")
        }
        return base
    }

    /// The claim link for publicKey: the console's claim form, its Scan QR
    /// and the phone app read it (auth.BuildClaimURL). hostname only
    /// pre-fills the device name.
    public static func claimURL(server: String, publicKey: String, hostname: String) -> String {
        let base = normalizeServerURL(server)
        var link = base + "/#desktop?claim_public_key="
            + queryEscape(publicKey.trimmingCharacters(in: .whitespacesAndNewlines))
            + "&wantastic_server=" + queryEscape(base)
        let host = claimHostname(hostname)
        if !host.isEmpty { link += "&hostname=" + queryEscape(host) }
        return link
    }

    /// The hostname as the claim link carries it: network suffixes and stock
    /// names that say nothing about the device are dropped
    /// (auth.ClaimHostname).
    public static func claimHostname(_ name: String) -> String {
        var host = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = host.lowercased()
        for suffix in [".local", ".lan", ".home", ".localdomain"] where lower.hasSuffix(suffix) {
            host = String(host.dropLast(suffix.count))
            break
        }
        switch host.lowercased() {
        case "", "localhost", "openwrt": return ""
        default: break
        }
        // Go cuts at 64 bytes and drops a split character.
        let utf8 = Array(host.utf8)
        if utf8.count > 64 {
            var cut = 64
            while cut > 0, String(bytes: utf8[0..<cut], encoding: .utf8) == nil { cut -= 1 }
            host = String(bytes: utf8[0..<cut], encoding: .utf8) ?? ""
        }
        return host
    }

    /// Go's url.QueryEscape: everything but A-Z a-z 0-9 - _ . ~ is
    /// percent-encoded and a space becomes "+". (Base64 keys carry + / =,
    /// which Foundation's query set leaves alone.)
    static func queryEscape(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            switch b {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"),
                 UInt8(ascii: "."), UInt8(ascii: "~"):
                out.append(Character(UnicodeScalar(b)))
            case UInt8(ascii: " "):
                out.append("+")
            default:
                out += String(format: "%%%02X", b)
            }
        }
        return out
    }

    /// This Mac's hostname (os.Hostname), e.g. "Office-Mac.local".
    public static func localHostname() -> String {
        var buf = [CChar](repeating: 0, count: 256)
        guard gethostname(&buf, buf.count) == 0 else { return "" }
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public enum SignInError: Error, Equatable, Sendable, LocalizedError {
    /// The core refused a claim op; the text is the core's.
    case core(String)
    /// The core's reply was not the JSON the op returns.
    case badReply

    public var errorDescription: String? {
        switch self {
        case .core(let text): return text
        case .badReply: return "unexpected answer from the core"
        }
    }
}

/// Waits for the console to approve a claim key and turns the claim into an
/// account configuration, through the Go core's claim.wait and
/// config.from_claim. `request` is the core's `wt_request` (JSON in, JSON
/// out); claim.wait blocks its thread for up to `timeoutS`, so `run` is
/// meant for a thread of its own, never the main thread or a Swift
/// concurrency executor.
public final class ClaimWaiter: @unchecked Sendable {
    public typealias CoreRequest = @Sendable (String) -> String?

    /// One claim.wait answer.
    public enum WaitResult: Equatable, Sendable {
        /// Approved; the claim object as JSON.
        case claimed(Data)
        /// Not approved yet.
        case pending
        /// The server could not be asked (network, server error).
        case failed(String)
    }

    private let key: ClaimKey
    private let stateDir: String
    private let request: CoreRequest
    private let timeoutS: Int
    private let retryDelay: TimeInterval
    private let pause: @Sendable (TimeInterval) -> Void
    private let lock = NSLock()
    private var cancelled = false

    /// timeoutS is each claim.wait's wait (the core caps it at 300 s);
    /// retryDelay is the pause after a failed ask (the daemon's claim poll).
    public init(key: ClaimKey, stateDir: String, request: @escaping CoreRequest, timeoutS: Int = 60,
                retryDelay: TimeInterval = 10, pause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.key = key
        self.stateDir = stateDir
        self.request = request
        self.timeoutS = timeoutS
        self.retryDelay = retryDelay
        self.pause = pause
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Stops the loop after the claim.wait in flight returns.
    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// Blocks until the key is claimed and returns the account configuration
    /// JSON (the `wt_start` config, which the tunnel takes as its "config"
    /// start option); nil once cancelled. onError hears each failed ask.
    public func run(onError: (String) -> Void = { _ in }) -> String? {
        while !isCancelled {
            let asked = Date()
            switch Self.parseWait(request(waitRequest())) {
            case .claimed(let claim):
                do {
                    return try Self.parseConfig(request(try configRequest(claim: claim)))
                } catch {
                    onError(error.localizedDescription)
                }
            case .pending:
                // A full wait asks again at once; a quick "not yet" (the
                // websocket was unavailable and the signed poll answered)
                // waits for the next poll, as the daemon does.
                if Date().timeIntervalSince(asked) >= retryDelay { continue }
            case .failed(let why):
                onError(why)
            }
            if isCancelled { break }
            pause(retryDelay)
        }
        return nil
    }

    func waitRequest() -> String {
        Self.json(["op": "claim.wait", "server": key.serverURL, "public_key": key.publicKey,
                   "timeout_s": timeoutS, "state_dir": stateDir])
    }

    func configRequest(claim: Data) throws -> String {
        let object = try JSONSerialization.jsonObject(with: claim)
        return Self.json(["op": "config.from_claim", "server": key.serverURL, "private_key": key.privateKey,
                          "public_key": key.publicKey, "claim": object])
    }

    static func parseWait(_ reply: String?) -> WaitResult {
        guard let reply, let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any] else {
            return .failed(SignInError.badReply.localizedDescription)
        }
        if let error = object["error"] as? String, !error.isEmpty { return .failed(error) }
        guard object["claimed"] as? Bool == true else { return .pending }
        guard let claim = object["claim"], JSONSerialization.isValidJSONObject(claim),
              let data = try? JSONSerialization.data(withJSONObject: claim) else {
            return .failed(SignInError.badReply.localizedDescription)
        }
        return .claimed(data)
    }

    static func parseConfig(_ reply: String?) throws -> String {
        guard let reply, let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any] else {
            throw SignInError.badReply
        }
        if let error = object["error"] as? String, !error.isEmpty { throw SignInError.core(error) }
        guard let config = object["config"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: config, options: [.withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            throw SignInError.badReply
        }
        return text
    }

    private static func json(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
