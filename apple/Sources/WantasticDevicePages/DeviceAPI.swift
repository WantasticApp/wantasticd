import Foundation
import WantasticConsoleAPI
import WantasticKit

/// The console calls a device page makes (MAC_MAIN_WINDOW.md section 5.2),
/// on the same encrypted console channel as the rest of the console. Every
/// call is a user action or the page opening: nothing here runs on a timer.
public protocol DeviceAPI: Sendable {
    /// The hub's stored snapshot (`WUSPService.GetDeviceState`, 8 s, as the
    /// web). nil when the device has none.
    func deviceState(publicKey: String) async throws -> WUSPDeviceState?
    /// One live re-read from the device (`SyncDeviceState`, up to 90 s on
    /// the hub). Only from Refresh.
    func syncDeviceState(publicKey: String) async throws
    /// Every device's stored snapshot (`ListDeviceStates`): the Devices
    /// list reads it once, for the remote-access buttons. The hub refuses it
    /// under a tag-limited share.
    func listDeviceStates() async throws -> [WUSPDeviceState]
    /// Ping from the Wantastic hub (`TenantPeerService.PingTenantPeer`,
    /// streaming): one event per reply, then the summary.
    func hubPing(peerID: String, count: Int) async throws -> AsyncThrowingStream<PingEvent, Error>
    /// One unary console call with a JSON body (the WUSP writes, device
    /// backups and the RouterOS API build on it; see WUSPWrites.swift,
    /// DeviceBackups.swift, RouterOS.swift). Fakes that don't need it get
    /// the default, which refuses.
    func rpc(_ service: String, _ method: String, json: Data, timeout: Duration) async throws -> Data
    /// The backup file downloads (HTTP with the console session;
    /// SnapshotDownloads.swift). nil where there is no console session.
    var downloads: SnapshotDownloadClient? { get }
}

/// A device API that cannot make the call (test and screenshot fixtures).
public enum DeviceAPIError: Error, Equatable, LocalizedError {
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let method): return "\(method) is not available here."
        }
    }
}

extension DeviceAPI {
    public var downloads: SnapshotDownloadClient? { nil }

    public func rpc(_ service: String, _ method: String, json: Data, timeout: Duration) async throws -> Data {
        throw DeviceAPIError.unsupported(service + "." + method)
    }
}

/// The live calls, over the console connection.
public struct LiveDeviceAPI: DeviceAPI {
    static let wusp = "WUSPService"
    static let peerService = "TenantPeerService"

    private let connection: ConsoleConnection
    public let downloads: SnapshotDownloadClient?

    public init(connection: ConsoleConnection, downloads: SnapshotDownloadClient? = nil) {
        self.connection = connection
        self.downloads = downloads
    }

    public func deviceState(publicKey: String) async throws -> WUSPDeviceState? {
        let body = try JSONSerialization.data(withJSONObject: ["peer_id": publicKey, "account_id": ""])
        let data = try await client().call(Self.wusp, "GetDeviceState", json: body, timeout: .seconds(8))
        return try WUSPDeviceState.decodeGetReply(data)
    }

    public func syncDeviceState(publicKey: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["peer_id": publicKey, "account_id": ""])
        let data = try await client().call(Self.wusp, "SyncDeviceState", json: body, timeout: .seconds(95))
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let error = (object["error"] as? String) ?? (object["message"] as? String) ?? ""
            if object["success"] as? Bool == false, !error.isEmpty { throw ConsoleError.refused(error) }
        }
    }

    public func listDeviceStates() async throws -> [WUSPDeviceState] {
        let data = try await client().call(Self.wusp, "ListDeviceStates", json: Data(#"{"account_id":""}"#.utf8),
                                           timeout: .seconds(20))
        return try WUSPDeviceState.decodeListReply(data)
    }

    public func hubPing(peerID: String, count: Int) async throws -> AsyncThrowingStream<PingEvent, Error> {
        let body = try JSONSerialization.data(withJSONObject: ["peer_id": peerID, "count": count, "timeout_ms": 1000])
        let raw = try await client().stream(Self.peerService, "PingTenantPeer", json: body,
                                            timeout: .seconds(max(10, count * 2 + 5)))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await item in raw {
                        if let event = try? JSONDecoder.console.decode(PingEvent.self, from: item) {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func rpc(_ service: String, _ method: String, json: Data, timeout: Duration) async throws -> Data {
        try await client().call(service, method, json: json, timeout: timeout)
    }

    private func client() async throws -> ConsoleClient {
        try await connection.currentClient()
    }
}
