import Foundation
import WantasticKit
import Observation

/// The remote-access state one console session's device pages share on
/// iPhone and iPad (MAC_MAIN_WINDOW.md section 8; the Mac window keeps the
/// same state in its MainWindowModel): the agent reports seen this session,
/// the one-shot check's results, and when they go out of date.
@MainActor
@Observable
public final class DeviceToolsState {
    /// The device's own reports, by public key, from snapshots read this session.
    public private(set) var reports: [String: RemoteAccessReport] = [:]
    /// Bumped when a check finishes, so views re-read the cache.
    public private(set) var checkVersion = 0
    public private(set) var checking: Set<String> = []
    @ObservationIgnored public let checkCache = RemoteCheckCache()
    /// The TCP connect the check uses (a fake in the UI fixtures).
    @ObservationIgnored public var probe: ReachabilityCheck.Probe
    @ObservationIgnored private var lastTunnelUp: Bool?

    public init(probe: @escaping ReachabilityCheck.Probe = ReachabilityCheck.tcpConnect) {
        self.probe = probe
    }

    /// A device page read its snapshot: its report (or none) is known.
    public func noteReport(_ report: RemoteAccessReport?, publicKey: String) {
        reports[WireGuardKey.canonical(publicKey)] = report
    }

    public func check(publicKey: String) -> RemoteCheckResult? {
        _ = checkVersion
        return checkCache.result(for: publicKey)
    }

    /// Agent report first, else the cached check (section 8.3).
    public func endpoints(publicKey: String) -> [RemoteEndpoint] {
        RemoteAccessResolver.endpoints(report: reports[WireGuardKey.canonical(publicKey)], check: check(publicKey: publicKey))
    }

    public func absences(publicKey: String) -> [RemoteAbsence] {
        RemoteAccessResolver.absences(report: reports[WireGuardKey.canonical(publicKey)], check: check(publicKey: publicKey))
    }

    /// Section 8.4: only from an opened device, only without the agent's
    /// report, only when this device's tunnel reaches it; three ports, once
    /// (until the result is 10 minutes old or the tunnel reconnects) unless
    /// `force` (the user's Check again). Returns whether it ran.
    @discardableResult
    public func runCheck(publicKey: String, address: String, access: DirectAccess, force: Bool = false) async -> Bool {
        guard RemoteAccessResolver.mayCheck(report: reports[WireGuardKey.canonical(publicKey)], access: access),
              !checking.contains(publicKey),
              force || checkCache.result(for: publicKey) == nil else { return false }
        checking.insert(publicKey)
        defer { checking.remove(publicKey) }
        let result = await ReachabilityCheck.run(host: LaunchTargets.bareAddress(address), probe: probe)
        checkCache.store(result, for: publicKey)
        checkVersion += 1
        return true
    }

    /// The tunnel's state changed: a reconnect makes every check stale.
    public func tunnelChanged(up: Bool) {
        if up, lastTunnelUp == false {
            checkCache.tunnelReconnected()
            checkVersion += 1
        }
        lastTunnelUp = up
    }

    /// The console signed out or the account changed.
    public func clear() {
        reports.removeAll()
        checkCache.tunnelReconnected()
        checkVersion += 1
    }
}
