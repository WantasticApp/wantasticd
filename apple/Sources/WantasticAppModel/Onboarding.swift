import Foundation

/// The first-run step (ios/APP_PLAN.md section 3): the data declaration
/// always comes first (guideline 5.4), then the device sign-in, then the
/// VPN configuration, then the app.
public enum OnboardingStep: Equatable, Sendable {
    case declaration
    case signIn
    case vpnPermission(denied: Bool)
    case ready

    public static func next(declarationAccepted: Bool, signedIn: Bool, hasVPNConfiguration: Bool,
                            permissionDenied: Bool) -> OnboardingStep {
        if !declarationAccepted { return .declaration }
        if !signedIn { return .signIn }
        if !hasVPNConfiguration { return .vpnPermission(denied: permissionDenied) }
        return .ready
    }
}
