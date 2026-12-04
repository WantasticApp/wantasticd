import Foundation

/// The identifiers that differ between the Mac and the iPhone/iPad app.
/// Every bundle ID, App Group, Keychain service and log subsystem reads
/// them from here, so the macOS values (and behaviour) stay exactly what
/// they were before the iOS app existed (apple/ios/APP_PLAN.md section 5.3).
public enum AppIdentity {
    #if os(iOS)
    public static let appBundleID = "app.wantastic.ios"
    public static let tunnelBundleID = "app.wantastic.ios.tunnel"
    public static let appGroup = "group.app.wantastic.ios"
    public static let platformName = "iOS"
    /// The console's app-session marker (ISPApp-TunnelHub docs/app-sessions.md).
    public static let consoleClient = "app-ios"
    #else
    /// The Mac app's direct (Developer ID) flavour, which has its own IDs
    /// (docs/macos-native-migration.md 1.2). Package code gets no build flag,
    /// so the flavour is read from the running bundle: the App Store app
    /// (`app.wantastic.mac`, `.tunnel`) and the unit tests keep the values
    /// below exactly as before.
    public static let isDirect: Bool = {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        return id == "app.wantastic.mac.direct" || id.hasPrefix("app.wantastic.mac.direct.")
    }()
    public static let appBundleID = isDirect ? "app.wantastic.mac.direct" : "app.wantastic.mac"
    public static let tunnelBundleID = isDirect ? "app.wantastic.mac.direct.tunnel" : "app.wantastic.mac.tunnel"
    /// The direct group is macOS-style and team-prefixed (a sandboxed system
    /// extension's group must start with the team ID).
    public static let appGroup = isDirect ? "7R6PNABZ7H.app.wantastic.mac.direct" : "group.app.wantastic.mac"
    public static let platformName = "macOS"
    public static let consoleClient = "app-mac"
    #endif

    /// The Keychain service of the console session.
    public static var keychainService: String { appBundleID + ".console" }
}

/// Console links opened from the app carry `client=app-ios` / `client=app-mac`
/// in their query string, so the web console hides purchase UI for the visit
/// (owner decision I-D4, App Review 3.1.1 / 3.1.3; the contract is
/// ISPApp-TunnelHub `docs/app-sessions.md`). The parameter goes in the real
/// query, before any `#` fragment: the console's hash routes (`/#desktop?…`
/// for the device claim) are not read for it.
public enum ConsoleLink {
    /// The query parameter's name.
    public static let parameter = "client"
    /// Hosts that are the web console (the production host; Debug builds add
    /// the staging/local portal they were pointed at).
    public static let consoleHosts: Set<String> = ["console.wantastic.app"]

    /// url with `client=<client>` in its query, other parameters and the
    /// fragment kept. A link that already carries the marker is returned
    /// unchanged (idempotent); a different `client` value is replaced. Links
    /// to hosts that are not the console (the privacy policy, the source
    /// code) are returned as they are unless `force` is set.
    public static func marked(_ url: URL, client: String = AppIdentity.consoleClient,
                              extraHosts: Set<String> = [], force: Bool = false) -> URL {
        guard force || isConsole(url, extraHosts: extraHosts),
              var c = URLComponents(url: url, resolvingAgainstBaseURL: true)
        else { return url }
        // Work on the encoded query so the other parameters keep their exact
        // bytes (a "+" or "%2F" is not re-encoded).
        let exact = parameter + "=" + client
        var pairs = (c.percentEncodedQuery ?? "").split(separator: "&").map(String.init)
        if pairs.contains(exact) { return url }
        pairs.removeAll { $0 == parameter || $0.hasPrefix(parameter + "=") }
        pairs.append(exact)
        c.percentEncodedQuery = pairs.joined(separator: "&")
        // An empty path before "?" reads oddly on a bare host ("https://h?x").
        if c.path.isEmpty { c.path = "/" }
        return c.url ?? url
    }

    /// The string form, for links kept as text (the claim link, QR codes).
    public static func marked(_ link: String, client: String = AppIdentity.consoleClient,
                              extraHosts: Set<String> = [], force: Bool = false) -> String {
        guard let url = URL(string: link) else { return link }
        return marked(url, client: client, extraHosts: extraHosts, force: force).absoluteString
    }

    /// Whether url points at the web console.
    public static func isConsole(_ url: URL, extraHosts: Set<String> = []) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased()
        else { return false }
        return consoleHosts.contains(host) || extraHosts.contains(host)
    }
}
