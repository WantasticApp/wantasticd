import Foundation

/// The console websocket over `URLSessionWebSocketTask`.
///
/// The upgrade carries `Origin` (the console refuses an upgrade without
/// one), a native `User-Agent` (the console lists it under the account's
/// sessions) and, when signed in, `Cookie: tenant_session=…` (which also
/// starts the account's live events). The session is ephemeral and keeps no
/// cookies of its own, so the only cookie sent is the one set here.
/// URLSession answers the console's websocket pings itself.
public final class URLSessionConsoleTransport: ConsoleTransport, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    public init(request: URLRequest) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 16 << 20
        task.resume()
    }

    public convenience init(url: URL, origin: String, userAgent: String, sessionToken: String?) {
        self.init(request: Self.request(url: url, origin: origin, userAgent: userAgent, sessionToken: sessionToken))
    }

    /// The upgrade request: `Origin`, `User-Agent` and the optional cookie.
    public static func request(url: URL, origin: String, userAgent: String, sessionToken: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.httpShouldHandleCookies = false
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let sessionToken, !sessionToken.isEmpty {
            request.setValue("tenant_session=\(sessionToken)", forHTTPHeaderField: "Cookie")
        }
        return request
    }

    public func send(_ text: String) async throws {
        do {
            try await task.send(.string(text))
        } catch {
            throw ConsoleError.connectionLost
        }
    }

    public func receive() async throws -> String {
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await task.receive()
        } catch {
            throw ConsoleError.connectionLost
        }
        switch message {
        case .string(let text):
            return text
        case .data(let data):
            return String(decoding: data, as: UTF8.self)
        @unknown default:
            return ""
        }
    }

    public func close() async {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}
