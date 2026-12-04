import Foundation

/// One WireGuard key, one live tunnel (docs/macos-native-migration.md 2.4):
/// the direct system extension shares the wantasticd daemon's state
/// directory, and so its device key. The extension therefore refuses to
/// start its tunnel unless the daemon's migration state hands it the device
/// (released and not rolling back, committed, done) or no daemon is
/// installed. It fails closed: a state file it cannot read, or a daemon
/// whose presence it cannot check, counts as a daemon that owns the tunnel.
public enum ExtensionStartGuard {
    /// The daemon's LaunchDaemon plist: install.sh writes it, the finish
    /// script and `--uninstall` remove it.
    public static let daemonPlist = URL(fileURLWithPath: "/Library/LaunchDaemons/com.wantastic.wantasticd.plist")

    public enum DaemonPresence: Equatable, Sendable { case absent, present, unknown }

    public enum StateFile: Equatable, Sendable {
        case absent
        case unreadable
        case state(DaemonMigrationState)
    }

    public static let refusalText = "The wantasticd background service on this Mac still runs its tunnel with this device's key. Finish moving to the Wantastic app (or uninstall wantasticd) first."

    /// nil when the native tunnel may start, else why not.
    public static func refusal(daemon: DaemonPresence, state: StateFile) -> String? {
        if case .state(let s) = state {
            switch s.state {
            case .committed, .done:
                return nil
            case .released where s.rollingBack != true:
                return nil
            default:
                break
            }
        }
        return daemon == .absent ? nil : refusalText
    }

    /// lstat of the daemon's plist: ENOENT is absent; any other failure
    /// (a sandbox denial included) is unknown.
    public static func daemonPresence(at url: URL = daemonPlist) -> DaemonPresence {
        var st = stat()
        if lstat(url.path, &st) == 0 { return .present }
        return errno == ENOENT ? .absent : .unknown
    }

    /// The daemon's migration/state.json as the root extension reads it.
    public static func readState(at url: URL = DirectFlavour.migrationStateFile) -> StateFile {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            return errno == ENOENT ? .absent : .unreadable
        }
        guard let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(DaemonMigrationState.self, from: data)
        else { return .unreadable }
        return .state(s)
    }

    /// The live check (the system extension's startTunnel).
    public static func check(plist: URL = daemonPlist, stateFile: URL = DirectFlavour.migrationStateFile) -> String? {
        refusal(daemon: daemonPresence(at: plist), state: readState(at: stateFile))
    }
}

/// On-demand after the move (docs 2.4 step 7.5): the daemon brought its
/// tunnel up at every boot, so once the native app owns the device the VPN
/// configuration gets an on-demand Connect rule, and the Mac keeps its
/// tunnel across reboots with nobody logged in. Applied once; a user who
/// turns it off later is not overridden.
public enum OnDemandPolicy {
    /// Set once the app applied it.
    public static let appliedKey = "WantasticOnDemandApplied"
    /// Read by WantasticControl's SystemTunnel (same string): while set, a
    /// Disconnect turns on-demand off first (so it sticks) and a Connect
    /// turns it back on.
    public static let keepOnDemandKey = "WantasticOnDemand"

    public static func shouldEnable(_ state: DaemonMigrationState?, alreadyApplied: Bool) -> Bool {
        guard !alreadyApplied, let state, state.alwaysOn == true else { return false }
        return state.state == .committed || state.state == .done
    }
}

/// The tunnel's activity for UpdateInstallPolicy, driven by the direct VPN
/// configuration's status changes: busy while connected (or unknown),
/// idle from the moment it went down, and nil when it was never seen up
/// (nothing to interrupt).
public struct TunnelActivity: Sendable, Equatable {
    public private(set) var connected: Bool?
    public private(set) var lastActive: Date?

    public init() {}

    public mutating func update(connected now: Bool, at date: Date) {
        if now || connected == true { lastActive = date }
        connected = now
    }

    public func lastTraffic(now: Date) -> Date? {
        switch connected {
        case .none, .some(true): return now
        case .some(false): return lastActive
        }
    }
}
