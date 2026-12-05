import SwiftUI
import WantasticAppModel
import WantasticConsole

/// The app's motion: springs where Reduce Motion is off, a short crossfade
/// where it is on. Views read `\.reducedMotion` (the system setting, or in
/// Debug UI tests `-UITestReduceMotion`) instead of the system value, so
/// both branches can be tested.
enum Motion {
    /// State morphs (the connect control, badges, checkmarks).
    static func spring(_ reduced: Bool) -> Animation {
        reduced ? .easeInOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.78)
    }

    /// List inserts, removals and reorders.
    static func list(_ reduced: Bool) -> Animation {
        reduced ? .easeInOut(duration: 0.2) : .snappy(duration: 0.32)
    }

    /// Counters (traffic, latency): digits roll; a crossfade with Reduce Motion.
    static func counter(_ reduced: Bool) -> Animation {
        reduced ? .easeInOut(duration: 0.15) : .smooth(duration: 0.35)
    }
}

private struct ReducedMotionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Reduce Motion as the app applies it.
    var reducedMotion: Bool {
        get { self[ReducedMotionKey.self] }
        set { self[ReducedMotionKey.self] = newValue }
    }
}

/// Sets `\.reducedMotion` from the system (and the UI-test override) and,
/// in UI tests, the forced colour scheme.
struct MotionEnvironment: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    func body(content: Content) -> some View {
        content
            .environment(\.reducedMotion, systemReduceMotion || Self.forcedReduceMotion)
            .modifier(ForcedColorScheme())
    }

    static var forcedReduceMotion: Bool {
        #if DEBUG
        UITestFixture.forcesReduceMotion
        #else
        false
        #endif
    }
}

private struct ForcedColorScheme: ViewModifier {
    func body(content: Content) -> some View {
        #if DEBUG
        if let dark = UITestFixture.forcedDarkMode {
            content.preferredColorScheme(dark ? .dark : .light)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension Haptic {
    /// SwiftUI's feedback for this haptic.
    var sensory: SensoryFeedback {
        switch self {
        case .success: return .success
        case .warning: return .warning
        case .error: return .error
        case .selection: return .selection
        case .lightImpact: return .impact(weight: .light)
        }
    }
}

/// A row value that rolls its digits when it changes (traffic, latency).
struct CounterRow: View {
    let title: String
    let value: String
    var icon: (String, WTTint)?
    @Environment(\.reducedMotion) private var reduced

    var body: some View {
        LabeledContent {
            Text(value)
                .font(WTType.rowTitle)
                .foregroundStyle(WTColor.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .contentTransition(reduced ? .opacity : .numericText())
                .animation(Motion.counter(reduced), value: value)
        } label: {
            RowLabel(title: title, icon: icon)
        }
        .accessibilityElement(children: .combine)
    }
}
