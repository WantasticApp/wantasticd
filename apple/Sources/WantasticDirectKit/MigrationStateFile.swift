import Foundation

/// The daemon's migration state (`migration/state.json`, written by
/// wantasticd's internal/update; no secrets). The file sits in the root-only
/// state directory, so the sandboxed app gets it from the daemon's
/// `/api/status` (DaemonClient.migrationState) or from its system extension
/// (`migrate.state` over XPC); `read` is for the extension and tests.
public struct DaemonMigrationState: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case idle, downloading, installed
        case waitingUser = "waiting_user"
        case ready, released, committed, done, deferred
        case blockedForeignApp = "blocked_foreign_app"
        case blockedNoGUIUser = "blocked_no_gui_user"
        case blockedOldMacOS = "blocked_macos_too_old"
        case unknown

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Phase(rawValue: raw) ?? .unknown
        }
    }

    public var state: Phase
    public var lastError: String?
    public var appVersion: String?
    /// The daemon brought its tunnel up at boot (recorded at release): the
    /// app turns on-demand on once the move is done.
    public var alwaysOn: Bool?
    /// A released handover is being undone: the native tunnel must not
    /// start (ExtensionStartGuard).
    public var rollingBack: Bool?
    /// Only in the extension's migrate.state reply: the daemon's
    /// LaunchDaemon plist exists (or its presence could not be checked).
    public var daemonInstalled: Bool?

    enum CodingKeys: String, CodingKey {
        case state
        case lastError = "last_error"
        case appVersion = "app_version"
        case alwaysOn = "always_on"
        case rollingBack = "rolling_back"
        case daemonInstalled = "daemon_installed"
    }

    public init(state: Phase, lastError: String? = nil, appVersion: String? = nil,
                alwaysOn: Bool? = nil, rollingBack: Bool? = nil, daemonInstalled: Bool? = nil) {
        self.state = state
        self.lastError = lastError
        self.appVersion = appVersion
        self.alwaysOn = alwaysOn
        self.rollingBack = rollingBack
        self.daemonInstalled = daemonInstalled
    }

    /// The state at url, nil when there is none or it cannot be read.
    public static func read(_ url: URL = DirectFlavour.migrationStateFile) -> DaemonMigrationState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DaemonMigrationState.self, from: data)
    }

    /// The app is in migration mode: the daemon installed it and still runs
    /// the tunnel. The app then shows only its migration window (no tray
    /// yet, two icons would confuse) until the move is done.
    public var needsMigrationWindow: Bool {
        switch state {
        case .installed, .waitingUser, .ready, .released, .committed, .deferred: return true
        default: return false
        }
    }

    /// The daemon's tunnel may still be up: the app must not connect its own.
    public var daemonOwnsTunnel: Bool {
        switch state {
        case .done, .committed: return false
        case .released: return rollingBack == true
        default: return true
        }
    }
}
