import Foundation
import WantasticKit

// Device backups (the web's DeviceBackups.svelte and WUSP Snapshots tab,
// shared/store/snapshot.ts): stored configuration snapshots of a device,
// on `WUSPService` ListSnapshots / CreateSnapshot /
// DeleteSnapshot / ProvisionDevice (UpdateSnapshot is unused by the web
// pages, so there is no rename). Downloading a RouterOS export goes
// through the portal's HTTP download ticket, which the native console has
// no session for (DEVICE_PARITY.md).

public struct DeviceBackup: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var proto: String
    public var peerID: String
    public var manufacturer: String
    public var productClass: String
    public var serialNumber: String
    public var softwareVersion: String
    public var createdAt: Date?
    public var updatedAt: Date?
    public var hasExport: Bool
    public var exportName: String
    public var exportSize: Int
    public var hasBinaryBackup: Bool
    public var binaryBackupName: String
    public var binaryBackupSize: Int
    /// TR-181 parameters in the stored WUSP snapshot (0 for RouterOS-only).
    public var fieldCount: Int

    /// Restore needs a stored WUSP snapshot (the web's apply condition).
    public var canRestore: Bool { (proto.isEmpty || proto == "wusp") && fieldCount > 0 }

    init(json o: [String: Any]) {
        func text(_ k: String) -> String {
            switch o[k] {
            case let s as String: return s
            case let n as NSNumber: return n.stringValue
            default: return ""
            }
        }
        func date(_ k: String) -> Date? {
            guard let v = Double(text(k)), v > 0 else { return nil }
            return Date(timeIntervalSince1970: v)
        }
        id = text("id")
        name = text("name")
        proto = text("protocol")
        peerID = text("peer_id")
        manufacturer = text("manufacturer")
        productClass = text("product_class")
        serialNumber = text("serial_number")
        softwareVersion = text("software_version")
        createdAt = date("created_at")
        updatedAt = date("updated_at")
        hasExport = o["has_backup"] as? Bool ?? false
        exportName = text("backup_name")
        exportSize = Int(text("backup_size")) ?? 0
        hasBinaryBackup = o["has_binary_backup"] as? Bool ?? false
        binaryBackupName = text("binary_backup_name")
        binaryBackupSize = Int(text("binary_backup_size")) ?? 0
        fieldCount = WUSPSnapshot.parse(o["device_snapshot"] as? String).count
    }
}

public enum DeviceBackupRPC {
    public static let timeout: Duration = .seconds(45)

    public static func listRequest(peerID: String, publicKey: String, name: String) throws -> Data {
        let ids = [peerID, publicKey].filter { !$0.isEmpty }
        return try WUSPRPC.encode(["protocol": "", "source_peer_ids": ids, "source_peer_name": ids.isEmpty ? "" : name])
    }

    public static func createRequest(peerID: String, name: String) throws -> Data {
        try WUSPRPC.encode(["peer_id": peerID, "name": name, "protocol": "wusp"])
    }

    public static func deleteRequest(id: String) throws -> Data {
        try WUSPRPC.encode(["id": id])
    }

    public static func provisionRequest(peerID: String, snapshotID: String) throws -> Data {
        try WUSPRPC.encode(["peer_id": peerID, "snapshot_id": snapshotID])
    }

    public static func decodeList(_ data: Data) throws -> [DeviceBackup] {
        let o = try WUSPRPC.object(data)
        let rows = (o["snapshots"] as? [[String: Any]]) ?? ((o["data"] as? [String: Any])?["snapshots"] as? [[String: Any]]) ?? []
        return rows.map(DeviceBackup.init(json:)).sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    /// This device's backups (the web's `peerSnapshots`): rows bound to its
    /// id or public key, or, for rows with no source peer, the same name.
    public static func forDevice(_ rows: [DeviceBackup], peerID: String, publicKey: String, name: String) -> [DeviceBackup] {
        let ids = Set([peerID, publicKey].filter { !$0.isEmpty })
        let lower = name.trimmingCharacters(in: .whitespaces).lowercased()
        return rows.filter { r in
            r.peerID.isEmpty ? r.name.trimmingCharacters(in: .whitespaces).lowercased() == lower : ids.contains(r.peerID)
        }
    }

    /// Create: the snapshot, or the console's message.
    public static func decodeOne(_ data: Data, fallback: String) throws -> DeviceBackup {
        let o = try WUSPRPC.object(data)
        guard o["success"] as? Bool == true, let s = o["snapshot"] as? [String: Any] else {
            throw ConsoleError.refused((o["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback)
        }
        return DeviceBackup(json: s)
    }

    /// Delete/provision: `{success, error}`.
    public static func decodeAck(_ data: Data, fallback: String) throws {
        let o = try WUSPRPC.object(data)
        guard o["success"] as? Bool == true else {
            throw ConsoleError.refused((o["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback)
        }
    }
}

extension DeviceAPI {
    public func listBackups(peerID: String, publicKey: String, name: String) async throws -> [DeviceBackup] {
        let body = try DeviceBackupRPC.listRequest(peerID: peerID, publicKey: publicKey, name: name)
        let rows = try DeviceBackupRPC.decodeList(try await rpc(WUSPRPC.service, "ListSnapshots", json: body, timeout: DeviceBackupRPC.timeout))
        return DeviceBackupRPC.forDevice(rows, peerID: peerID, publicKey: publicKey, name: name)
    }

    public func createBackup(peerID: String, name: String) async throws -> DeviceBackup {
        let body = try DeviceBackupRPC.createRequest(peerID: peerID, name: name)
        let data = try await rpc(WUSPRPC.service, "CreateSnapshot", json: body, timeout: .seconds(95))
        return try DeviceBackupRPC.decodeOne(data, fallback: "Create failed")
    }

    public func deleteBackup(id: String) async throws {
        let data = try await rpc(WUSPRPC.service, "DeleteSnapshot", json: try DeviceBackupRPC.deleteRequest(id: id),
                                 timeout: DeviceBackupRPC.timeout)
        try DeviceBackupRPC.decodeAck(data, fallback: "Delete failed")
    }

    public func applyBackup(peerID: String, snapshotID: String) async throws {
        let body = try DeviceBackupRPC.provisionRequest(peerID: peerID, snapshotID: snapshotID)
        let data = try await rpc(WUSPRPC.service, "ProvisionDevice", json: body, timeout: .seconds(95))
        try DeviceBackupRPC.decodeAck(data, fallback: "Apply failed")
    }
}
