import Foundation
import WantasticKit

/// Where the console lives: the websocket, the session endpoints and the web
/// pages "Open in browser" goes to. Production is
/// `https://console.wantastic.app`. In Debug builds only,
/// `WANTASTIC_CONSOLE_URL` points the app at a staging or local portal; a
/// Release build always uses production, so no environment variable can send
/// the password or the session cookie to another host.
public struct ConsoleEndpoints: Sendable, Equatable {
    public let base: URL

    public static let production = ConsoleEndpoints(base: URL(string: "https://console.wantastic.app")!)
    public static let overrideVariable = "WANTASTIC_CONSOLE_URL"

    public init(base: URL) {
        self.base = base
    }

    /// Production; in a Debug build, the http(s) URL in
    /// `WANTASTIC_CONSOLE_URL` when it is set.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> ConsoleEndpoints {
        #if DEBUG
        return override(environment) ?? .production
        #else
        return .production
        #endif
    }

    /// The staging or local portal named by `WANTASTIC_CONSOLE_URL`; nil
    /// when unset or not an http(s) URL with a host. Used by Debug builds only.
    static func override(_ environment: [String: String]) -> ConsoleEndpoints? {
        guard let raw = environment[overrideVariable]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty,
              let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty
        else { return nil }
        var c = URLComponents()
        c.scheme = scheme
        c.host = host
        c.port = url.port
        return c.url.map(ConsoleEndpoints.init(base:))
    }

    /// `scheme://host[:port]`, sent as `Origin` on the upgrade and on
    /// `/api/session` and `/api/logout` (the console checks it).
    public var origin: String {
        var text = (base.scheme ?? "https") + "://" + (base.host ?? "")
        if let port = base.port { text += ":\(port)" }
        return text
    }

    /// `wss://host/ws` (`ws://` for an http base).
    public var websocket: URL {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.scheme = base.scheme == "http" ? "ws" : "wss"
        c.path = "/ws"
        return c.url!
    }

    public var session: URL { base.appendingPathComponent("api/session") }
    public var logout: URL { base.appendingPathComponent("api/logout") }
    /// The app hand-off exchange (I-D2, docs/app-console-handoff.md): a
    /// one-time code from the claim approval for the console session.
    public var appHandoffExchange: URL { base.appendingPathComponent("api/app-handoff/exchange") }

    /// The web console page for a native screen.
    public func web(_ page: WebPage) -> URL {
        URL(string: page.path, relativeTo: base)!.absoluteURL
    }

    /// `Wantastic/<version> (macOS <version>; native)`: the console records
    /// it per session and lists it under the account's sessions.
    public static func userAgent(appVersion: String, osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        let os = "\(osVersion.majorVersion).\(osVersion.minorVersion)" + (osVersion.patchVersion > 0 ? ".\(osVersion.patchVersion)" : "")
        return "Wantastic/\(appVersion) (\(AppIdentity.platformName) \(os); native)"
    }
}

/// The web console's pages (console/src/lib/routes.ts `routePath`). Plans
/// are bought on the web only (owner decision 2026-12-05): the Account page
/// has one Upgrade / Manage subscription button that opens `billing`.
public enum WebPage: Sendable, Equatable {
    case dashboard
    case devices
    case device(id: String, section: String = "overview")
    case topology
    case access
    case accountProfile
    case login
    case resetPassword
    /// Plans and subscription (owner decision 2026-12-05: web checkout
    /// everywhere). Opened unmarked: the console sends visits marked as an
    /// app session away from its purchase pages.
    case billing

    public var path: String {
        switch self {
        case .dashboard: return "/dashboard"
        case .devices: return "/devices"
        case .device(let id, let section):
            let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
            return "/devices/\(escaped)/\(section)"
        case .topology: return "/topology"
        case .access: return "/access/rules"
        case .accountProfile: return "/accounts/profile"
        case .login: return "/login"
        case .resetPassword: return "/reset-password"
        case .billing: return "/billing"
        }
    }
}
