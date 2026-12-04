import Foundation

/// What to answer in `request(_:actionForReplacingExtension:withExtension:)`
/// (docs 3.4): replace when the bundled system extension differs from the
/// installed one in either version string, in either direction (a rollback
/// build replaces too); cancel when both are equal.
public enum ExtensionReplacement: Equatable, Sendable {
    case replace, cancel

    public static func decide(installedShort: String, installedBuild: String,
                              bundledShort: String, bundledBuild: String) -> ExtensionReplacement {
        installedShort == bundledShort && installedBuild == bundledBuild ? .cancel : .replace
    }
}
