import Darwin
import Foundation
import WantasticKit
import Network

/// The parts of a network path that tell the core it moved: the physical
/// interfaces, their addresses, the gateways and the address families.
/// Equal snapshots are the same network as far as P2P candidates go.
public struct NetworkPathSnapshot: Equatable, Sendable {
    public var satisfied: Bool
    /// "name:type" of each usable interface, in the system's preference order.
    public var interfaces: [String]
    public var gateways: [String]
    /// "name address" of each usable interface's IPv4 addresses and IPv6
    /// /64 prefixes (InterfaceAddresses.read). Another Wi-Fi network with
    /// the same gateway address, or a new DHCP lease, shows up only here.
    public var addresses: [String]
    public var supportsIPv4: Bool
    public var supportsIPv6: Bool

    public init(satisfied: Bool, interfaces: [String] = [], gateways: [String] = [], addresses: [String] = [],
                supportsIPv4: Bool = true, supportsIPv6: Bool = false) {
        self.satisfied = satisfied
        self.interfaces = interfaces
        self.gateways = gateways
        self.addresses = addresses
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
    }

    /// Whether other puts this device on the same physical network: the
    /// same set of interfaces with the same one preferred, with the same
    /// addresses, through the same gateways. The order of the other
    /// interfaces and the IPv4/IPv6 support flags are left out: they flip
    /// without the uplink moving (CLAT, the tunnel's own settings being
    /// applied). IPv6 addresses count by /64, so a new temporary address is
    /// not a change either. A change that is no move for P2P (a renewed
    /// lease with another address on the same router, say) still reaches
    /// the core, which compares its own candidates and does nothing more
    /// than register when they did not move.
    public func sameNetwork(as other: NetworkPathSnapshot) -> Bool {
        satisfied == other.satisfied && interfaces.first == other.interfaces.first
            && Set(interfaces) == Set(other.interfaces) && Set(gateways) == Set(other.gateways)
            && Set(addresses) == Set(other.addresses)
    }

    /// What moved since old, for the core's log and diagnostics
    /// ("interfaces en0:wifi -> en7:wiredEthernet,en0:wifi; gateways").
    public func changes(from old: NetworkPathSnapshot) -> String {
        var parts: [String] = []
        if Set(interfaces) != Set(old.interfaces) || interfaces.first != old.interfaces.first {
            parts.append("interfaces \(old.interfaces.joined(separator: ",")) -> \(interfaces.joined(separator: ","))")
        }
        if Set(gateways) != Set(old.gateways) { parts.append("gateways") }
        if Set(addresses) != Set(old.addresses) { parts.append("addresses") }
        return parts.isEmpty ? "path" : parts.joined(separator: "; ")
    }

    public init(_ path: NWPath, addresses read: (Set<String>) -> [String] = InterfaceAddresses.read) {
        let names = Set(path.availableInterfaces.map(\.name))
        self.init(
            satisfied: path.status == .satisfied,
            interfaces: path.availableInterfaces.map { "\($0.name):\($0.type)" },
            gateways: path.gateways.map { "\($0)" },
            addresses: read(names),
            supportsIPv4: path.supportsIPv4,
            supportsIPv6: path.supportsIPv6
        )
    }
}

/// The addresses of a path's interfaces, which `NWPath` does not carry.
public enum InterfaceAddresses {
    /// "name address" for each IPv4 address and "name prefix/64" for each
    /// IPv6 one on the named interfaces, sorted. Link-local addresses are
    /// left out: every network has them.
    public static func read(_ names: Set<String>) -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out = Set<String>()
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let name = String(cString: entry.pointee.ifa_name)
            guard names.contains(name), let sa = entry.pointee.ifa_addr else { continue }
            switch Int32(sa.pointee.sa_family) {
            case AF_INET:
                let bytes = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }
                }
                if let key = key(name: name, address: bytes) { out.insert(key) }
            case AF_INET6:
                let bytes = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                }
                if let key = key(name: name, address: bytes) { out.insert(key) }
            default:
                continue
            }
        }
        return out.sorted()
    }

    /// The snapshot's entry for one address (4 or 16 bytes, network order),
    /// or nil for a link-local or unusable one.
    static func key(name: String, address bytes: [UInt8]) -> String? {
        switch bytes.count {
        case 4:
            if bytes[0] == 169 && bytes[1] == 254 || bytes == [0, 0, 0, 0] { return nil }
            return "\(name) \(bytes.map(String.init).joined(separator: "."))"
        case 16:
            if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 || bytes.allSatisfy({ $0 == 0 }) { return nil }
            let groups = stride(from: 0, to: 8, by: 2).map { String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16) }
            return "\(name) \(groups.joined(separator: ":"))::/64"
        default:
            return nil
        }
    }
}

/// Where path updates come from: `NWPathMonitor` in the extension, a fake
/// in tests. `start` delivers every update on `queue`, the first one (the
/// current path) right away.
public protocol NetworkPathSource: AnyObject, Sendable {
    func start(queue: DispatchQueue, _ handler: @escaping @Sendable (NetworkPathSnapshot) -> Void)
    func cancel()
}

/// `NWPathMonitor` without the tunnel's own utun (`.other`) and loopback, so
/// the tunnel coming up or its settings changing is not a path change.
/// A cancelled `NWPathMonitor` cannot start again, so each `start` makes a
/// new one: the session starts a watcher on this source at every start.
public final class SystemNetworkPathSource: NetworkPathSource, @unchecked Sendable {
    // Touched only from a watcher's queue, where `start` and `cancel` run;
    // the session stops one watcher before it starts the next.
    private var monitor: NWPathMonitor?

    public init() {}

    public func start(queue: DispatchQueue, _ handler: @escaping @Sendable (NetworkPathSnapshot) -> Void) {
        monitor?.cancel()
        let m = NWPathMonitor(prohibitedInterfaceTypes: [.other, .loopback])
        m.pathUpdateHandler = { handler(NetworkPathSnapshot($0)) }
        monitor = m
        m.start(queue: queue)
    }

    public func cancel() {
        monitor?.cancel()
        monitor = nil
    }
}

/// Watches the network path and calls `onChange` once a change has settled
/// (CONTRACT.md, P2P section: the extension sends `network.changed` so the
/// core gathers its P2P candidates and punches again at once).
///
/// A switch between Wi-Fi, Ethernet and cellular arrives as a burst of
/// updates; only the path that holds for `debounce` counts, and only when it
/// is another physical network than the last one reported
/// (`NetworkPathSnapshot.sameNetwork`). The first update is the path the
/// tunnel started on, so it is not reported; nor is a path with no network,
/// where there is nothing to punch from.
public final class NetworkPathWatcher: @unchecked Sendable {
    private let source: any NetworkPathSource
    private let debounce: DispatchTimeInterval
    private let onChange: @Sendable (String) -> Void
    // Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: AppIdentity.tunnelBundleID + ".path")
    private var running = false
    private var reported: NetworkPathSnapshot?
    private var latest: NetworkPathSnapshot?
    private var settle: DispatchWorkItem?

    /// onChange gets what moved (NetworkPathSnapshot.changes), the
    /// `reason` the core logs and shows in its diagnostics.
    public init(source: any NetworkPathSource, debounce: DispatchTimeInterval = .seconds(1),
                onChange: @escaping @Sendable (String) -> Void) {
        self.source = source
        self.debounce = debounce
        self.onChange = onChange
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            source.start(queue: queue) { [weak self] snapshot in self?.receive(snapshot) }
        }
    }

    /// Stops watching; a change still settling is dropped.
    public func stop() {
        queue.sync {
            guard running else { return }
            running = false
            source.cancel()
            settle?.cancel()
            settle = nil
            reported = nil
            latest = nil
        }
    }

    private func receive(_ snapshot: NetworkPathSnapshot) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard running else { return }
        guard reported != nil else {
            reported = snapshot
            return
        }
        latest = snapshot
        settle?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.settled() }
        settle = item
        queue.asyncAfter(deadline: .now() + debounce, execute: item)
    }

    private func settled() {
        guard running, let latest, latest.satisfied, let previous = reported, !latest.sameNetwork(as: previous) else {
            return
        }
        reported = latest
        onChange(latest.changes(from: previous))
    }
}
