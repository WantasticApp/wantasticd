import Foundation
import Network

/// The parts of a network path that tell the core it moved: the physical
/// interfaces, the gateways and the address families. Equal snapshots are
/// the same network as far as P2P candidates go.
public struct NetworkPathSnapshot: Equatable, Sendable {
    public var satisfied: Bool
    /// "name:type" of each usable interface, in the system's preference order.
    public var interfaces: [String]
    public var gateways: [String]
    public var supportsIPv4: Bool
    public var supportsIPv6: Bool

    public init(satisfied: Bool, interfaces: [String] = [], gateways: [String] = [], supportsIPv4: Bool = true, supportsIPv6: Bool = false) {
        self.satisfied = satisfied
        self.interfaces = interfaces
        self.gateways = gateways
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
    }

    public init(_ path: NWPath) {
        self.init(
            satisfied: path.status == .satisfied,
            interfaces: path.availableInterfaces.map { "\($0.name):\($0.type)" },
            gateways: path.gateways.map { "\($0)" },
            supportsIPv4: path.supportsIPv4,
            supportsIPv6: path.supportsIPv6
        )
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
/// differs from the last one reported. The first update is the path the
/// tunnel started on, so it is not reported; nor is a path with no network,
/// where there is nothing to punch from.
public final class NetworkPathWatcher: @unchecked Sendable {
    private let source: any NetworkPathSource
    private let debounce: DispatchTimeInterval
    private let onChange: @Sendable () -> Void
    // Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: "app.wantastic.mac.tunnel.path")
    private var running = false
    private var reported: NetworkPathSnapshot?
    private var latest: NetworkPathSnapshot?
    private var settle: DispatchWorkItem?

    public init(source: any NetworkPathSource, debounce: DispatchTimeInterval = .seconds(1), onChange: @escaping @Sendable () -> Void) {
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
        guard running, let latest, latest.satisfied, latest != reported else { return }
        reported = latest
        onChange()
    }
}
