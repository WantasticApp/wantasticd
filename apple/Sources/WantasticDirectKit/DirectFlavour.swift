import Foundation

/// The direct (Developer ID) flavour of the Mac app: its identifiers, paths
/// and the code requirements the two sides check
/// (docs/macos-native-migration.md 1.2 and 1.4). The App Store flavour never
/// uses this module.
public enum DirectFlavour {
    public static let teamID = "7R6PNABZ7H"
    public static let appBundleID = "app.wantastic.mac.direct"
    public static let tunnelBundleID = "app.wantastic.mac.direct.tunnel"
    /// macOS-style, team-prefixed App Group (a sandboxed system extension's
    /// group must start with the team ID).
    public static let appGroup = "7R6PNABZ7H.app.wantastic.mac.direct"
    /// The system extension's XPC service: an immediate child of the group.
    public static let machServiceName = "7R6PNABZ7H.app.wantastic.mac.direct.tunnel"
    /// The store app, for the "both installed" checks (1.2).
    public static let storeAppBundleID = "app.wantastic.mac"

    /// The system extension's state directory: the daemon's own, reached
    /// through a sandbox temporary exception (1.4, preferred variant). The
    /// handover is then not a copy: the native core opens the files the
    /// daemon used.
    public static let stateDirectory = URL(fileURLWithPath: "/Library/Application Support/Wantastic", isDirectory: true)
    /// The daemon's migration state (read-only for the app: root 0644).
    public static let migrationStateFile = stateDirectory.appendingPathComponent("migration/state.json")
    /// The daemon's local API port file.
    public static let ipcPortFile = URL(fileURLWithPath: "/tmp/wantasticd_ipc_port")

    /// The requirement the system extension's XPC listener puts on its
    /// peers: our team's signature on the direct app (any of Apple
    /// Development or Developer ID, so a development build can talk to a
    /// development sysex).
    public static let appPeerRequirement =
        #"anchor apple generic and identifier "app.wantastic.mac.direct" and certificate leaf[subject.OU] = "7R6PNABZ7H""#
    /// The requirement the app puts on the XPC service it connects to.
    public static let tunnelPeerRequirement =
        #"anchor apple generic and identifier "app.wantastic.mac.direct.tunnel" and certificate leaf[subject.OU] = "7R6PNABZ7H""#

    /// Whether a bundle ID belongs to the direct flavour.
    public static func isDirect(bundleID: String?) -> Bool {
        guard let id = bundleID else { return false }
        return id == appBundleID || id.hasPrefix(appBundleID + ".")
    }
}
