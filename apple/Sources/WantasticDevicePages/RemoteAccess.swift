import Foundation
import WantasticKit
#if canImport(Network)
import Network
#endif

/// The remote-access services a device can be opened with
/// (MAC_MAIN_WINDOW.md section 8).
public enum RemoteKind: String, Sendable, CaseIterable, Identifiable, Hashable {
    case ssh, vnc, rdp

    public var id: String { rawValue }

    /// The well-known port: the only ports the one-shot check may touch.
    public var defaultPort: Int {
        switch self {
        case .ssh: return 22
        case .vnc: return 5900
        case .rdp: return 3389
        }
    }

    public var symbol: String {
        switch self {
        case .ssh: return "terminal"
        case .vnc: return "rectangle.on.rectangle"
        case .rdp: return "pc"
        }
    }

    /// The device-page action id (`device-action-<id>`).
    public var actionID: String { rawValue }
}

/// One service from `Device.WUSP_RemoteAccess.Service.{i}.`.
public struct RemoteService: Sendable, Equatable, Identifiable {
    public enum Enabled: String, Sendable { case yes = "true", no = "false", unknown }
    public enum BindScope: String, Sendable { case any, loopback, address }

    public var id: String { "\(kind.rawValue):\(port)" }
    public var kind: RemoteKind
    public var product: String
    public var port: Int
    public var enabled: Enabled
    public var listening: Bool
    public var bindScope: BindScope
    public var requiresNLA: Bool

    public init(kind: RemoteKind, product: String = "", port: Int, enabled: Enabled = .unknown, listening: Bool,
                bindScope: BindScope = .any, requiresNLA: Bool = false) {
        self.kind = kind
        self.product = product
        self.port = port
        self.enabled = enabled
        self.listening = listening
        self.bindScope = bindScope
        self.requiresNLA = requiresNLA
    }

    /// Usable from another machine: listening, not switched off, not bound
    /// to loopback only (section 8.3).
    public var isUsable: Bool { listening && enabled != .no && bindScope != .loopback }
}

/// What the agent reported (`Device.WUSP_RemoteAccess.`).
public struct RemoteAccessReport: Sendable, Equatable {
    public static let prefix = "Device.WUSP_RemoteAccess."
    public static let maxServices = 8

    public var collectedAt: Date?
    public var platform: String?
    public var services: [RemoteService]

    public init(collectedAt: Date? = nil, platform: String? = nil, services: [RemoteService]) {
        self.collectedAt = collectedAt
        self.platform = platform
        self.services = services
    }

    /// nil when the device does not report the object (routers, old
    /// agents, phones): then only the one-shot check can tell.
    public static func from(_ s: WUSPSnapshot) -> RemoteAccessReport? {
        let p = prefix
        guard s.has(p) else { return nil }
        var services: [RemoteService] = []
        for i in s.instances(p + "Service.").prefix(maxServices) {
            let q = p + "Service.\(i)."
            guard let raw = s.string(q + "Kind")?.lowercased(), let kind = RemoteKind(rawValue: raw) else { continue }
            let port = s.int(q + "Port").flatMap { (1...65_535).contains($0) ? $0 : nil } ?? kind.defaultPort
            let enabled = RemoteService.Enabled(rawValue: s.string(q + "Enabled")?.lowercased() ?? "") ?? .unknown
            let scope = RemoteService.BindScope(rawValue: s.string(q + "BindScope")?.lowercased() ?? "") ?? .any
            services.append(RemoteService(kind: kind, product: s.string(q + "Product") ?? "", port: port, enabled: enabled,
                                          listening: s.bool(q + "Listening") ?? false, bindScope: scope,
                                          requiresNLA: s.bool(q + "RequiresNLA") ?? false))
        }
        return RemoteAccessReport(collectedAt: s.date(p + "CollectedAt"), platform: s.string(p + "Platform"),
                                  services: services)
    }
}

/// The result of the one-shot TCP check (section 8.4).
public struct RemoteCheckResult: Sendable, Equatable {
    public var open: Set<RemoteKind>
    public var checkedAt: Date

    public init(open: Set<RemoteKind>, checkedAt: Date) {
        self.open = open
        self.checkedAt = checkedAt
    }
}

/// A service the UI offers: what to open, and where it came from.
public struct RemoteEndpoint: Sendable, Equatable, Identifiable {
    /// agent: the device's own report; check: this Mac's one-shot check;
    /// scan: the console's port scan (a fallback before either exists).
    public enum Source: Sendable, Equatable { case agent, check, scan }
    public var id: RemoteKind { kind }
    public var kind: RemoteKind
    public var port: Int
    public var requiresNLA: Bool
    public var source: Source

    public init(kind: RemoteKind, port: Int, requiresNLA: Bool = false, source: Source) {
        self.kind = kind
        self.port = port
        self.requiresNLA = requiresNLA
        self.source = source
    }
}

/// Why a kind is not offered, for the Tools tab's remote-access card.
public enum RemoteAbsence: Sendable, Equatable {
    /// The OS setting is off.
    case off(RemoteKind)
    /// It listens only on the device itself.
    case loopbackOnly(RemoteKind)
    /// On, but nothing listens.
    case notListening(RemoteKind)
    /// The check got no answer (never called "closed": ACL, firewall or timeout).
    case noAnswer(RemoteKind)
}

/// Section 8.3: what to show for a device.
public enum RemoteAccessResolver {
    /// The agent's report wins; without one, the check's open ports; else
    /// nothing. One endpoint per kind, in ssh, vnc, rdp order.
    public static func endpoints(report: RemoteAccessReport?, check: RemoteCheckResult?,
                                 scannedPorts: [Int] = []) -> [RemoteEndpoint] {
        if let report {
            var out: [RemoteEndpoint] = []
            for kind in RemoteKind.allCases {
                if let s = report.services.first(where: { $0.kind == kind && $0.isUsable }) {
                    out.append(RemoteEndpoint(kind: kind, port: s.port, requiresNLA: s.requiresNLA, source: .agent))
                }
            }
            return out
        }
        guard let check else {
            // The console's port scan found the well-known port open.
            return RemoteKind.allCases.filter { scannedPorts.contains($0.defaultPort) }
                .map { RemoteEndpoint(kind: $0, port: $0.defaultPort, source: .scan) }
        }
        return RemoteKind.allCases.filter { check.open.contains($0) }
            .map { RemoteEndpoint(kind: $0, port: $0.defaultPort, source: .check) }
    }

    /// The absences worth explaining (a kind that is offered never is).
    public static func absences(report: RemoteAccessReport?, check: RemoteCheckResult?) -> [RemoteAbsence] {
        let offered = Set(endpoints(report: report, check: check).map(\.kind))
        var out: [RemoteAbsence] = []
        if let report {
            for kind in RemoteKind.allCases where !offered.contains(kind) {
                guard let s = report.services.first(where: { $0.kind == kind }) else { continue }
                if s.enabled == .no {
                    out.append(.off(kind))
                } else if s.listening && s.bindScope == .loopback {
                    out.append(.loopbackOnly(kind))
                } else if !s.listening {
                    out.append(.notListening(kind))
                }
            }
        } else if let check {
            for kind in RemoteKind.allCases where !check.open.contains(kind) { out.append(.noAnswer(kind)) }
        }
        return out
    }

    /// Whether the one-shot check may run for this device: only without the
    /// agent's report, and only when the tunnel reaches it (section 8.5).
    public static func mayCheck(report: RemoteAccessReport?, access: DirectAccess) -> Bool {
        report == nil && access == .ok
    }
}

/// Whether a console device and this Mac's VPN are in the same account.
public enum AccountMatch: Sendable, Equatable {
    /// Proven: the device is a peer of this tunnel, the console account lists
    /// this Mac, the tenant IDs agree, or the device sits in this Mac's
    /// overlay subnet.
    case same
    /// Proven different (no input proves it today; kept for a hub-provided
    /// tenant ID on both sides).
    case different
    /// Nothing proves either way. Tools stay available with a warning.
    case unknown
}

/// Matches a console device to this Mac's VPN account. The core and the
/// console name things differently: the core's peer list spells keys in hex
/// and holds only the hub and the peers it has punched (a subset of the
/// account), the console spells keys in base64, and the hub names an
/// account's overlay "tenant-" plus the first 8 characters of its tenant ID.
/// Anything that fails to prove "same" is unknown: a warning, never a block.
public enum AccountIdentity {
    /// "e2322aa9" from the hub's overlay account name "tenant-e2322aa9".
    public static func overlayTenantPrefix(_ name: String?) -> String? {
        guard let name else { return nil }
        let t = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard t.hasPrefix("tenant-") else { return nil }
        let rest = t.dropFirst(7)
        guard rest.count >= 6, rest.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        return String(rest)
    }

    /// True for the hub's generated overlay name ("tenant-e2322aa9"): an ID,
    /// never something to show a person.
    public static func isGeneratedName(_ name: String?) -> Bool { overlayTenantPrefix(name) != nil }

    public static func match(devicePublicKey: String, deviceAddress: String, tunnelPeerKeys: [String],
                             thisMacInConsoleAccount: Bool, vpnTenant: String?, consoleTenantID: String?,
                             thisMacAddresses: [String]) -> AccountMatch {
        if !devicePublicKey.isEmpty, tunnelPeerKeys.contains(where: { WireGuardKey.same($0, devicePublicKey) }) {
            return .same
        }
        if thisMacInConsoleAccount { return .same }
        // A matching tenant prefix proves the same account. A mismatch is
        // not treated as proof of another account: where the core's account
        // gets a "tenant-…" name is not confirmed, and an unsure match must
        // never block (it falls through to the subnet, then unknown).
        if let prefix = overlayTenantPrefix(vpnTenant), let tenant = consoleTenantID?.lowercased(), !tenant.isEmpty,
           tenant.hasPrefix(prefix) {
            return .same
        }
        if inOverlaySubnet(deviceAddress, of: thisMacAddresses) { return .same }
        return .unknown
    }

    /// The device's VPN address lies in one of this Mac's overlay subnets
    /// (the address's own prefix when it has one between /8 and /30, else
    /// the overlay's /24).
    public static func inOverlaySubnet(_ address: String, of mine: [String]) -> Bool {
        guard let device = ipv4(bare(address)) else { return false }
        for cidr in mine {
            let parts = cidr.split(separator: "/", maxSplits: 1)
            guard let own = ipv4(String(parts.first ?? "")) else { continue }
            var bits = parts.count == 2 ? Int(parts[1]) ?? 32 : 32
            if bits < 8 || bits > 30 { bits = 24 }
            let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << UInt32(32 - bits)
            if own & mask == device & mask && own != device { return true }
        }
        return false
    }

    private static func bare(_ s: String) -> String {
        String(s.split(separator: "/").first ?? "")
    }

    private static func ipv4(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var v: UInt32 = 0
        for p in parts {
            guard let n = UInt32(p), n <= 255 else { return nil }
            v = v << 8 | n
        }
        return v
    }
}

/// Section 8.5: can this Mac reach the device directly?
public enum DirectAccess: Sendable, Equatable {
    case ok
    /// The tunnel is not connected.
    case tunnelDown
    /// The device is proven to be in another account than this Mac's VPN
    /// (named when known).
    case otherAccount(String?)
    /// The device is offline.
    case offline(String)
    /// No VPN address is known for it.
    case noAddress

    /// An unknown account match is `.ok`: the tools stay available and the
    /// screen may warn (AccountMatch.unknown), never block.
    public static func evaluate(tunnelUp: Bool, account: AccountMatch, deviceOnline: Bool, deviceName: String,
                                hasAddress: Bool, vpnAccountName: String?) -> DirectAccess {
        if !tunnelUp { return .tunnelDown }
        if !hasAddress { return .noAddress }
        if account == .different { return .otherAccount(vpnAccountName) }
        if !deviceOnline { return .offline(deviceName) }
        return .ok
    }
}

// MARK: - The one-shot check

/// Section 8.4: three TCP connects (22, 5900, 3389) to the device's VPN
/// address, 1.5 s each, in parallel, closed as soon as they are ready, no
/// payload. Only when the user opens the device, never from rows, Home,
/// search or the tray, and never for other ports.
public enum ReachabilityCheck {
    /// The only ports this check ever touches.
    public static let ports: [RemoteKind: Int] = [.ssh: 22, .vnc: 5900, .rdp: 3389]
    public static let timeout: Duration = .milliseconds(1500)

    /// A TCP connect: true when it was accepted within the timeout.
    public typealias Probe = @Sendable (_ host: String, _ port: Int, _ timeout: Duration) async -> Bool

    public static func run(host: String, now: @Sendable () -> Date = Date.init,
                           probe: @escaping Probe = tcpConnect) async -> RemoteCheckResult {
        let open = await withTaskGroup(of: (RemoteKind, Bool).self) { group in
            for kind in RemoteKind.allCases {
                let port = ports[kind]!
                group.addTask { (kind, await probe(host, port, timeout)) }
            }
            var open = Set<RemoteKind>()
            for await (kind, ok) in group where ok { open.insert(kind) }
            return open
        }
        return RemoteCheckResult(open: open, checkedAt: now())
    }

    /// The default probe, over Network.framework.
    public static let tcpConnect: Probe = { host, port, timeout in
        #if canImport(Network)
        guard let p = NWEndpoint.Port(rawValue: UInt16(port)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
        let once = OnceFlag()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.take() { connection.cancel(); cont.resume(returning: true) }
                case .failed, .cancelled, .waiting:
                    if once.take() { connection.cancel(); cont.resume(returning: false) }
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            Task {
                try? await Task.sleep(for: timeout)
                if once.take() { connection.cancel(); cont.resume(returning: false) }
            }
        }
        #else
        return false
        #endif
    }
}

/// A flag that is taken once, from any thread.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}

/// The check's results, per device, for 10 minutes or until the tunnel
/// reconnects (section 8.4).
@MainActor
public final class RemoteCheckCache {
    public static let lifetime: TimeInterval = 600
    private var results: [String: (RemoteCheckResult, Int)] = [:]
    private var generation = 0

    public init() {}

    /// The tunnel reconnected: every result is out of date.
    public func tunnelReconnected() {
        generation += 1
        results.removeAll()
    }

    public func result(for deviceKey: String, now: Date = Date()) -> RemoteCheckResult? {
        guard let (result, gen) = results[WireGuardKey.canonical(deviceKey)], gen == generation,
              now.timeIntervalSince(result.checkedAt) < Self.lifetime else { return nil }
        return result
    }

    public func store(_ result: RemoteCheckResult, for deviceKey: String) {
        results[WireGuardKey.canonical(deviceKey)] = (result, generation)
    }
}
