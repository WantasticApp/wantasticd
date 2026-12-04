import Foundation
import WantasticControl
import WantasticTray

/// A haptic the iOS app plays, chosen here (pure, tested on macOS) and played
/// by SwiftUI's `.sensoryFeedback`, which already stays silent when the user
/// turned System Haptics off. Following the HIG: only for results the user
/// waits for, never for every tap.
public enum Haptic: Equatable, Sendable {
    /// Connected, ping all answered, account deleted.
    case success
    /// Something worked partly (some peers did not answer), or a step is
    /// about to destroy data (the account deletion sheet).
    case warning
    /// An action failed or was refused (connect blocked, op error).
    case error
    /// A setting changed (exit-node offer, local access).
    case selection
    /// A choice took effect (an exit node chosen).
    case lightImpact
}

/// One haptic to play; `id` changes every time, so the same haptic twice in
/// a row still plays twice.
public struct HapticPulse: Equatable, Sendable {
    public var haptic: Haptic?
    public var id: Int

    public init(haptic: Haptic? = nil, id: Int = 0) {
        self.haptic = haptic
        self.id = id
    }

    /// The next pulse carrying `haptic`.
    public func next(_ haptic: Haptic) -> HapticPulse {
        HapticPulse(haptic: haptic, id: id &+ 1)
    }
}

public enum Haptics {
    /// The connect control's state changed: success when the tunnel comes
    /// up from off and when it goes off from up (both are what the user
    /// asked for), a warning when it loses the hub. Nothing for other moves.
    ///
    /// `daemonDown` is "no status read yet" (app launch) or a failed read,
    /// not a user action: moves to or from it are silent, so opening the
    /// app with the tunnel already up does not buzz.
    public static func hero(from old: TrayState, to new: TrayState) -> Haptic? {
        guard old != new, old != .daemonDown else { return nil }
        switch new {
        case .connected:
            // Back from "no internet" or from an exit node is not a new
            // connection: no success buzz for those.
            return old == .disconnected ? .success : nil
        case .exitActive:
            // The exit node's choice plays its own haptic.
            return nil
        case .noInternet:
            return .warning
        case .disconnected:
            return isUp(old) ? .success : nil
        case .daemonDown, .notSignedIn:
            return nil
        }
    }

    /// "Ping all" finished: success when every peer answered, a warning
    /// when some did not, an error when none did or the core refused it.
    /// No peers to ping is not a failure.
    public static func pingAll(_ reply: PingResponse?) -> Haptic {
        guard let reply, reply.error.isEmpty else { return .error }
        let sent = reply.results.filter { $0.sent > 0 }
        if sent.isEmpty { return .success }
        let answered = sent.filter { $0.received > 0 }.count
        if answered == sent.count { return .success }
        return answered == 0 ? .error : .warning
    }

    /// A switch's op finished: selection when it took the value asked for,
    /// error when it failed or the core kept the old value.
    public static func toggle(requested: Bool, now: Bool?, failed: Bool) -> Haptic {
        if failed { return .error }
        return now == requested ? .selection : .error
    }

    static func isUp(_ s: TrayState) -> Bool {
        s == .connected || s == .exitActive || s == .noInternet
    }
}
