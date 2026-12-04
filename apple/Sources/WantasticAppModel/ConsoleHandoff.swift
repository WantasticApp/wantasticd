import CryptoKit
import Foundation
import Security
import WantasticKit

/// One sign-in (owner decision I-D2): approving the device claim in the
/// console also signs the app's console in. The app side of the contract in
/// docs/app-console-handoff.md:
///
/// 1. The app opens the claim link in `ASWebAuthenticationSession` with the
///    app-session marker in the query (`client=app-ios`) and, in the claim
///    route's own parameters, `return_to=wantastic://claimed`, a random
///    `app_state` and `app_challenge` = base64url(SHA-256(verifier)) with
///    `app_challenge_method=S256` (PKCE, RFC 7636).
/// 2. After the approval the portal redirects to
///    `wantastic://claimed?code=<one-time code>&state=<app_state>`.
/// 3. The app checks the state and exchanges the code with its verifier
///    (`POST /api/app-handoff/exchange`) for the console session cookie.
///
/// Until the portal does step 2 the callback never comes: the claim still
/// completes through `claim.wait`, the app closes the sheet itself, and the
/// Console tab offers its own sign-in (the fallback). No token is ever put
/// in a URL; the device key is never a console credential.
///
/// The custom-scheme callback is not safe to turn on: a phished claim link
/// carries the attacker's challenge, and any app can register `wantastic`.
/// The portal mints no code for it; the https callback in the doc's "Next
/// steps" comes first.
public struct ConsoleHandoff: Equatable, Sendable {
    public static let callbackScheme = "wantastic"
    public static let callbackHost = "claimed"
    public static var returnTo: String { callbackScheme + "://" + callbackHost }

    /// The PKCE verifier (kept in memory only).
    public let verifier: String
    /// Binds the callback to this sign-in.
    public let state: String

    public init(verifier: String, state: String) {
        self.verifier = verifier
        self.state = state
    }

    /// A fresh hand-off: 32 random bytes each, base64url.
    public static func make() -> ConsoleHandoff {
        ConsoleHandoff(verifier: randomToken(), state: randomToken())
    }

    /// base64url(SHA-256(verifier)) without padding.
    public var challenge: String {
        Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// The claim link to open: the app marker in the real query, the
    /// hand-off request beside the claim's own parameters (the console's
    /// claim page reads them from its hash route).
    public func claimURL(_ claimLink: String, client: String = AppIdentity.consoleClient) -> URL? {
        guard var c = URLComponents(string: claimLink) else { return nil }
        let extra = [
            "return_to=" + Self.queryEscape(Self.returnTo),
            "app_state=" + Self.queryEscape(state),
            "app_challenge=" + Self.queryEscape(challenge),
            "app_challenge_method=S256",
        ].joined(separator: "&")
        if let fragment = c.percentEncodedFragment, !fragment.isEmpty {
            c.percentEncodedFragment = fragment + (fragment.contains("?") ? "&" : "?") + extra
        } else {
            let query = c.percentEncodedQuery.map { $0.isEmpty ? extra : $0 + "&" + extra } ?? extra
            c.percentEncodedQuery = query
        }
        guard let url = c.url else { return nil }
        return ConsoleLink.marked(url, client: client, force: true)
    }

    /// What came back to the app.
    public enum Callback: Equatable, Sendable {
        /// A one-time code for this sign-in: exchange it.
        case code(String)
        /// No callback, another URL, or a state that is not ours: use the
        /// console's own sign-in.
        case fallback
    }

    public func callback(_ url: URL?) -> Callback {
        guard let url, url.scheme?.lowercased() == Self.callbackScheme, url.host?.lowercased() == Self.callbackHost,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty, code.count <= 512
        else { return .fallback }
        return .code(code)
    }

    static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: 0...255, using: &rng) }
        }
        return base64url(Data(bytes))
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Everything but A-Z a-z 0-9 - _ . ~ percent-encoded.
    static func queryEscape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")) ?? s
    }
}

/// The hand-off around the sign-in sheet, apart from the UI so its order is
/// testable. `claim.wait` returns on the approval itself, while the portal
/// redirects to the callback only after it has minted the code: the claim
/// usually wins, so the sheet stays open for `grace` before the app closes
/// it, instead of losing the code.
public struct HandoffFlow: Sendable {
    /// How long the sheet waits for the callback after the claim completed.
    public static let grace: Duration = .seconds(5)

    /// Whether the portal redirects with a hand-off code at all. Not yet
    /// (docs/app-console-handoff.md): until it does, no callback can come and
    /// waiting would only keep the sheet up after every approval. Turn on
    /// with the portal's https callback.
    public static let portalRedirects = false

    /// The hand-off the claim links carry: one per sign-in, reused by "Open
    /// again" and "Open in Safari", so a late callback from an earlier
    /// attempt still matches. Cleared once its code is taken (single use).
    public private(set) var pending: ConsoleHandoff?
    public private(set) var sheetOpen = false
    /// Whether a callback can still arrive after the claim (`portalRedirects`).
    public let expectsCallback: Bool

    public init(expectsCallback: Bool = HandoffFlow.portalRedirects) {
        self.expectsCallback = expectsCallback
    }

    /// A claim link is about to open, in the sheet or in Safari.
    public mutating func begin(sheet: Bool) -> ConsoleHandoff {
        let handoff = pending ?? ConsoleHandoff.make()
        pending = handoff
        if sheet { sheetOpen = true }
        return handoff
    }

    /// The sheet is gone without a completion (the app closed it, or it
    /// never started).
    public mutating func sheetClosed() {
        sheetOpen = false
    }

    public enum Close: Equatable, Sendable {
        /// No sheet open.
        case none
        /// Close the sheet now (no hand-off can still arrive).
        case now
        /// Keep the sheet open for `grace`, then close it.
        case afterGrace
    }

    /// `claim.wait` returned the configuration: when to close the sheet.
    public func claimed() -> Close {
        guard sheetOpen else { return .none }
        return pending != nil && expectsCallback ? .afterGrace : .now
    }

    public enum Outcome: Equatable, Sendable {
        case exchange(code: String, handoff: ConsoleHandoff)
        /// Nothing to exchange: the console's own sign-in stays.
        case fallback
    }

    /// The sheet completed (callback URL or nil), or a callback reached the
    /// app from Safari.
    public mutating func received(_ url: URL?, fromSheet: Bool) -> Outcome {
        if fromSheet { sheetOpen = false }
        guard let handoff = pending, case .code(let code) = handoff.callback(url) else { return .fallback }
        pending = nil
        return .exchange(code: code, handoff: handoff)
    }
}
