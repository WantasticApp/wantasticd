import Foundation
import WantasticKit

/// One HTTP exchange. The app uses `EphemeralHTTP`; tests use a fake.
public protocol HTTPTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// An ephemeral URLSession that keeps and sends no cookies of its own: the
/// session cookie is read from `Set-Cookie` and kept in the Keychain only.
public struct EphemeralHTTP: HTTPTransport {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration)
    }

    public func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ConsoleHTTPError.badResponse }
        return (data, http)
    }
}

public enum ConsoleHTTPError: Error, Equatable, Sendable {
    /// The portal refused the session (`/api/session` status).
    case status(Int)
    /// No `tenant_session` cookie in the answer.
    case noSessionCookie
    case badResponse
}

/// The portal's HTTP session endpoints, as the web console calls them
/// (`shared/store/auth.ts`): `POST /api/session` turns a hub session token
/// into a portal session (`tenant_session` cookie, 30 days with
/// `remember_me`), `POST /api/logout {"all": false}` ends it.
public struct ConsoleHTTP: Sendable {
    public static let cookieName = "tenant_session"
    private let endpoints: ConsoleEndpoints
    private let http: any HTTPTransport
    private let userAgent: String

    public init(endpoints: ConsoleEndpoints, http: any HTTPTransport = EphemeralHTTP(), userAgent: String) {
        self.endpoints = endpoints
        self.http = http
        self.userAgent = userAgent
    }

    /// Creates the portal session for a hub session token from
    /// `TenantLogin` and returns its cookie value and expiry.
    public func createSession(grpcSessionToken: String, tenantID: String, email: String,
                              rememberMe: Bool = true) async throws -> StoredSession {
        var request = jsonRequest(endpoints.session)
        let body: [String: Any] = [
            "grpc_session_token": grpcSessionToken,
            "tenant_id": tenantID,
            "email": email,
            "remember_me": rememberMe,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await http.perform(request)
        guard (200..<300).contains(response.statusCode) else { throw ConsoleHTTPError.status(response.statusCode) }
        guard let cookie = Self.sessionCookie(response, url: endpoints.session) else { throw ConsoleHTTPError.noSessionCookie }
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let reported = (payload?["expires_at"] as? String).flatMap { FlexDate.parse($0) }
        let fallback = Date().addingTimeInterval(rememberMe ? 30 * 86_400 : 8 * 3_600)
        return StoredSession(token: cookie.value, expiresAt: reported ?? cookie.expiresDate ?? fallback,
                             tenantID: tenantID, email: email)
    }

    /// Ends the portal session (this account only). Best effort: the token
    /// is forgotten locally either way.
    /// The one-sign-in hand-off (I-D2, docs/app-console-handoff.md): trades
    /// the one-time code the portal returned to `wantastic://claimed` and
    /// the PKCE verifier for the console session, answered like
    /// `/api/session` (the `tenant_session` cookie, `tenant_id`, `email`,
    /// `expires_at`). Any failure, a 404 from a portal without the endpoint
    /// included, leaves the console's own sign-in.
    public func exchangeAppHandoff(code: String, verifier: String, devicePublicKey: String,
                                   client: String = AppIdentity.consoleClient) async throws -> StoredSession {
        var request = jsonRequest(endpoints.appHandoffExchange)
        let body: [String: Any] = [
            "code": code,
            "code_verifier": verifier,
            "device_public_key": devicePublicKey,
            "client": client,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await http.perform(request)
        guard (200..<300).contains(response.statusCode) else { throw ConsoleHTTPError.status(response.statusCode) }
        guard let cookie = Self.sessionCookie(response, url: endpoints.appHandoffExchange) else {
            throw ConsoleHTTPError.noSessionCookie
        }
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let tenantID = payload?["tenant_id"] as? String, !tenantID.isEmpty else {
            throw ConsoleHTTPError.badResponse
        }
        let email = payload?["email"] as? String ?? ""
        let reported = (payload?["expires_at"] as? String).flatMap { FlexDate.parse($0) }
        return StoredSession(token: cookie.value, expiresAt: reported ?? cookie.expiresDate ?? Date().addingTimeInterval(30 * 86_400),
                             tenantID: tenantID, email: email)
    }

    public func logout(token: String) async {
        var request = jsonRequest(endpoints.logout)
        request.setValue("\(Self.cookieName)=\(token)", forHTTPHeaderField: "Cookie")
        request.httpBody = Data(#"{"all":false}"#.utf8)
        _ = try? await http.perform(request)
    }

    private func jsonRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(endpoints.origin, forHTTPHeaderField: "Origin")
        request.setValue(endpoints.origin + "/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// The `tenant_session` cookie among the answer's `Set-Cookie` headers.
    static func sessionCookie(_ response: HTTPURLResponse, url: URL) -> HTTPCookie? {
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let k = key as? String, let v = value as? String { fields[k] = v }
        }
        return HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            .first { $0.name == cookieName && !$0.value.isEmpty }
    }
}
