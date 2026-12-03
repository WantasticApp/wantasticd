import Foundation
import WantasticKit

/// A device's status change, from a `peer_event` whose payload type is
/// `status_change` (redis_handler.go `handlePeerStatusEvent`):
/// `{"type":"status_change","peerId","isOnline","timestamp","endpoint",
/// "last_seen_at","rx_bytes","tx_bytes"}`.
public struct PeerStatusChange: Sendable, Equatable {
    public var peerID: String
    public var isOnline: Bool
    public var endpoint: String?
    public var lastSeen: Date?
    public var rxBytes: Int64?
    public var txBytes: Int64?

    public init(peerID: String, isOnline: Bool, endpoint: String? = nil, lastSeen: Date? = nil,
                rxBytes: Int64? = nil, txBytes: Int64? = nil) {
        self.peerID = peerID
        self.isOnline = isOnline
        self.endpoint = endpoint
        self.lastSeen = lastSeen
        self.rxBytes = rxBytes
        self.txBytes = txBytes
    }
}

/// What a console event means for the device screens.
public enum PeerEventKind: Sendable, Equatable {
    case status(PeerStatusChange)
    /// Something else about a device changed (`peer_added`,
    /// `peer_removed`, `peer_updated`, …): refetch.
    case changed(type: String, peerID: String)

    /// The `changed` type of a removed device.
    public static let removed = "peer_removed"

    private struct Payload: Decodable {
        var type: String
        var peerId: String
        var isOnline: Bool?
        var endpoint: String?
        var lastSeenAt: FlexDate?
        var lastHandshakeTime: FlexDate?
        var timestamp: FlexDate?
        var rxBytes: FlexInt64?
        var txBytes: FlexInt64?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = c.lenient(.type, "")
            peerId = c.lenient(.peerId, "")
            isOnline = c.lenient(.isOnline)
            endpoint = c.lenient(.endpoint)
            lastSeenAt = c.lenient(.lastSeenAt)
            lastHandshakeTime = c.lenient(.lastHandshakeTime)
            timestamp = c.lenient(.timestamp)
            rxBytes = c.lenient(.rxBytes)
            txBytes = c.lenient(.txBytes)
        }

        private enum CodingKeys: String, CodingKey {
            case type, peerId, isOnline, endpoint, lastSeenAt, lastHandshakeTime, timestamp, rxBytes, txBytes
        }
    }

    /// nil for events that are not about a device.
    public static func parse(_ event: ConsoleEvent) -> PeerEventKind? {
        guard event.type == "peer_event" || event.type == "peer_status",
              let p = try? JSONDecoder.console.decode(Payload.self, from: event.payload), !p.peerId.isEmpty
        else { return nil }
        if let online = p.isOnline, p.type == "status_change" || p.type.isEmpty || event.type == "peer_status" {
            let seen = p.lastSeenAt?.date ?? p.lastHandshakeTime?.date ?? (online ? p.timestamp?.date : nil)
            return .status(PeerStatusChange(peerID: p.peerId, isOnline: online, endpoint: p.endpoint, lastSeen: seen,
                                            rxBytes: p.rxBytes?.value, txBytes: p.txBytes?.value))
        }
        return .changed(type: p.type, peerID: p.peerId)
    }
}

extension Peer {
    /// This device with a status change applied.
    public func applying(_ change: PeerStatusChange) -> Peer {
        var copy = self
        copy.isOnline = change.isOnline
        if let endpoint = change.endpoint, !endpoint.isEmpty { copy.endpoint = endpoint }
        if let seen = change.lastSeen { copy.lastSeenAt = seen }
        if let rx = change.rxBytes { copy.rxBytes = rx }
        if let tx = change.txBytes { copy.txBytes = tx }
        return copy
    }
}
