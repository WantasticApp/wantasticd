import Foundation
import WantasticConsoleAPI

// Downloading a stored backup's RouterOS export (`.rsc`) or binary
// `.backup` (web: DeviceBackups.svelte `download`). The portal serves the
// file over HTTP, not as a console RPC:
//   1. POST /api/snapshot/download-ticket {"id","artifact","peer_id"}
//      → {"url": "/api/snapshot/download?ticket=…", "expires_in": 60}
//   2. GET that URL → the file (single use, within a minute).
// Both need the console's `tenant_session` cookie and a same-origin
// `Origin`; the app already holds that session (Keychain) and sends it
// on the console websocket, so it sends it here the same way.

public enum SnapshotArtifact: String, Sendable {
    /// The RouterOS export script (`.rsc`).
    case export
    /// The RouterOS binary `.backup`.
    case binary
}

public enum SnapshotDownloadError: Error, Equatable, LocalizedError {
    case noSession
    case refused(String)
    case badTicket

    public var errorDescription: String? {
        switch self {
        case .noSession: return "Sign in to the console again, then try the download."
        case .refused(let m): return m
        case .badTicket: return "The console didn't return a download link. Try again."
        }
    }
}

public struct SnapshotDownloadClient: Sendable {
    let endpoints: ConsoleEndpoints
    let http: any HTTPTransport
    let token: @Sendable () async -> String?
    let userAgent: String

    public init(endpoints: ConsoleEndpoints, http: any HTTPTransport = EphemeralHTTP(), userAgent: String = "Wantastic",
                token: @escaping @Sendable () async -> String?) {
        self.endpoints = endpoints
        self.http = http
        self.token = token
        self.userAgent = userAgent
    }

    static func ticketRequest(endpoints: ConsoleEndpoints, token: String, userAgent: String, id: String,
                              artifact: SnapshotArtifact, peerID: String) throws -> URLRequest {
        var r = URLRequest(url: endpoints.base.appendingPathComponent("api/snapshot/download-ticket"))
        r.httpMethod = "POST"
        r.httpShouldHandleCookies = false
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue(endpoints.origin, forHTTPHeaderField: "Origin")
        r.setValue(endpoints.origin + "/", forHTTPHeaderField: "Referer")
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("\(ConsoleHTTP.cookieName)=\(token)", forHTTPHeaderField: "Cookie")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["id": id, "artifact": artifact.rawValue, "peer_id": peerID])
        return r
    }

    /// The ticket's relative URL, checked to be the download path only.
    static func ticketURL(_ data: Data, status: Int) throws -> String {
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status == 200 else {
            throw SnapshotDownloadError.refused((o["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "HTTP \(status)")
        }
        guard let url = o["url"] as? String, url.hasPrefix("/api/snapshot/download?ticket=") else { throw SnapshotDownloadError.badTicket }
        return url
    }

    /// The file name from `Content-Disposition`, else a sensible one.
    static func filename(_ response: HTTPURLResponse, fallback: String) -> String {
        let header = response.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        if let r = header.range(of: "filename=\"") {
            let rest = header[r.upperBound...]
            if let end = rest.firstIndex(of: "\"") {
                let name = String(rest[..<end]).replacingOccurrences(of: "/", with: "_")
                if !name.isEmpty { return name }
            }
        }
        return fallback
    }

    /// One fresh single-use ticket, then the file.
    public func download(id: String, artifact: SnapshotArtifact, peerID: String, name: String) async throws -> (data: Data, filename: String) {
        guard let token = await token(), !token.isEmpty else { throw SnapshotDownloadError.noSession }
        let (body, response) = try await http.perform(try Self.ticketRequest(endpoints: endpoints, token: token, userAgent: userAgent,
                                                                              id: id, artifact: artifact, peerID: peerID))
        let path = try Self.ticketURL(body, status: response.statusCode)
        guard let url = URL(string: path, relativeTo: endpoints.base)?.absoluteURL else { throw SnapshotDownloadError.badTicket }
        var get = URLRequest(url: url)
        get.httpShouldHandleCookies = false
        get.setValue("\(ConsoleHTTP.cookieName)=\(token)", forHTTPHeaderField: "Cookie")
        get.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (file, fileResponse) = try await http.perform(get)
        guard fileResponse.statusCode == 200, !file.isEmpty else {
            let o = (try? JSONSerialization.jsonObject(with: file)) as? [String: Any]
            throw SnapshotDownloadError.refused((o?["error"] as? String) ?? "HTTP \(fileResponse.statusCode)")
        }
        let safe = name.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespaces)
        let fallback = (safe.isEmpty ? "backup" : safe) + (artifact == .export ? ".rsc" : ".backup")
        return (file, Self.filename(fileResponse, fallback: fallback))
    }
}
