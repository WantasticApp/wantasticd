import Foundation

/// When Sparkle may install a downloaded update (docs 3.1): a menu-bar app
/// rarely quits, so the app installs at a quiet moment instead: the tunnel
/// idle for 10 minutes, or 02:00-05:00 local time, and at the latest 24 h
/// after the download. Critical updates install at once.
public struct UpdateInstallPolicy: Sendable {
    public var idleThreshold: TimeInterval = 10 * 60
    public var quietHours: Range<Int> = 2..<5
    public var maxDelay: TimeInterval = 24 * 3600

    public init() {}

    public func installNow(now: Date, downloadedAt: Date, lastTraffic: Date?, critical: Bool,
                           calendar: Calendar = .current) -> Bool {
        if critical { return true }
        if now.timeIntervalSince(downloadedAt) >= maxDelay { return true }
        if let last = lastTraffic, now.timeIntervalSince(last) >= idleThreshold { return true }
        if lastTraffic == nil { return true }
        return quietHours.contains(calendar.component(.hour, from: now))
    }
}

/// The Sparkle channels the app accepts: the default channel always, plus
/// "beta" when `defaults write app.wantastic.mac.direct
/// WantasticUpdateChannel beta` is set (test Macs, docs 3.3).
public enum UpdateChannels {
    public static let defaultsKey = "WantasticUpdateChannel"

    public static func allowed(_ defaults: UserDefaults = .standard) -> Set<String> {
        defaults.string(forKey: defaultsKey) == "beta" ? ["beta"] : []
    }
}
