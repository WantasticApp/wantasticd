import Foundation

/// Whether the macOS Application Firewall's stealth mode is on. In stealth
/// mode the Mac answers no ping, so other devices' pings to it over
/// Wantastic time out while connections work; the More menu says so.
///
/// Read-only and sandbox-safe, nothing is run. The notice is shown only on a
/// reliable signal, the firewall's preferences file
/// (`/Library/Preferences/com.apple.alf.plist`: `globalstate` >= 1 and
/// `stealthenabled` == 1), which exists up to macOS 14. Where it is absent
/// (macOS 15 and later) or unreadable the answer is nil and the notice
/// stays hidden. Not used, on purpose:
/// - `socketfilterfw --getstealthmode`: it cannot reach its daemon from the
///   sandbox and then reports the firewall and stealth mode as off;
/// - the `net.inet.tcp.blackhole` / `net.inet.udp.blackhole` sysctls: an
///   administrator can set them without stealth mode, and their link to the
///   stealth switch is unverified, so they would show a wrong notice.
public enum FirewallStealth {
    static let preferencesPath = "/Library/Preferences/com.apple.alf.plist"

    public static func isOn() -> Bool? {
        isOn(preferences: readPreferences())
    }

    /// The decision from the preferences file (nil when absent or
    /// unreadable: unknown, no notice).
    static func isOn(preferences: [String: Any]?) -> Bool? {
        guard let preferences, let global = (preferences["globalstate"] as? NSNumber)?.intValue else {
            return nil
        }
        let stealth = (preferences["stealthenabled"] as? NSNumber)?.intValue ?? 0
        return global >= 1 && stealth == 1
    }

    static func readPreferences() -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: preferencesPath) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}
