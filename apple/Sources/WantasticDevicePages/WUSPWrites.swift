import Foundation
import WantasticKit

// The WUSP write calls the web console makes (shared/store/wusp.ts):
// SendGet, SendSet, SendOperate, SendAdd, SendDelete and GetSupportedDM, on
// the console channel's `WUSPService`. Requests and replies are mapped by the
// pure functions in `WUSPRPC` (unit-tested); `DeviceAPI` sends them. Every
// call is a click: nothing here runs on a timer.

/// One TR-181 parameter and its value, as text.
public struct WUSPParam: Sendable, Equatable, Hashable, Codable {
    public var path: String
    public var value: String

    public init(_ path: String, _ value: String) {
        self.path = path
        self.value = value
    }
}

/// One supported data-model row (`GetSupportedDM`).
public struct WUSPSupportedDMEntry: Sendable, Equatable {
    public var path: String
    public var access: String
    public var type: String
    public var isObject: Bool

    public init(path: String, access: String, type: String = "", isObject: Bool = false) {
        self.path = path
        self.access = access
        self.type = type
        self.isObject = isObject
    }
}

/// What the device made of a write: done, waiting for the device to
/// confirm (the acknowledgement was lost; the web treats this as "may well
/// have landed"), or refused with a message that is safe to show.
public enum WUSPOutcome: Sendable, Equatable {
    case success
    case pending
    case failed(String)

    public var succeeded: Bool { self == .success }
    /// Success or pending: the change is shown at once.
    public var accepted: Bool { !isFailure }
    public var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
    public var message: String? {
        if case .failed(let m) = self { return m }
        return nil
    }
}

/// `SendAdd`'s reply.
public struct WUSPAddReply: Sendable, Equatable {
    public var outcome: WUSPOutcome
    public var instancePath: String
    public var createdPaths: [String]
}

/// `SendOperate`'s reply.
public struct WUSPOperateReply: Sendable, Equatable {
    public var outcome: WUSPOutcome
    public var outputs: [WUSPParam]
}

/// A path the web would refuse before sending (canonical* in wusp.ts).
public enum WUSPPathError: Error, Equatable, LocalizedError {
    case empty
    case operationNotAllowed(String)
    case templateInstance(String)
    case notAnOperation(String)
    case missingObject(String)

    public var errorDescription: String? {
        switch self {
        case .empty: return "A WUSP path is required."
        case .operationNotAllowed(let p): return "\(p) is an operation, not a parameter or object."
        case .templateInstance(let p): return "\(p) must use a concrete instance number."
        case .notAnOperation(let p): return "\(p) must end with ()."
        case .missingObject(let p): return "\(p) must include its object path."
        }
    }
}

/// The web's path canonicalisation, so a bad path never reaches the device.
public enum WUSPPaths {
    /// `canonicalParamPath`.
    public static func parameter(_ path: String) throws -> String {
        let t = path.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { throw WUSPPathError.empty }
        guard !t.hasSuffix("()") else { throw WUSPPathError.operationNotAllowed(t) }
        guard !t.contains("{i}") else { throw WUSPPathError.templateInstance(t) }
        return t
    }

    /// `canonicalObjectPath`: always ends with ".".
    public static func object(_ path: String) throws -> String {
        let t = try parameter(path)
        return t.hasSuffix(".") ? t : t + "."
    }

    /// `canonicalDeletePath`.
    public static func delete(_ path: String) throws -> String {
        try parameter(path)
    }

    /// `canonicalOperateTarget`: `Device.Reboot()`.
    public static func operation(_ path: String) throws -> String {
        let t = path.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { throw WUSPPathError.empty }
        guard t.hasSuffix("()") else { throw WUSPPathError.notAnOperation(t) }
        guard !t.contains("{i}") else { throw WUSPPathError.templateInstance(t) }
        let bare = t.dropLast(2)
        guard let dot = bare.lastIndex(of: "."), dot > bare.startIndex, bare.index(after: dot) < bare.endIndex else {
            throw WUSPPathError.missingObject(t)
        }
        return t
    }

    /// The web's `isReadOnlyOperatePath`: these refresh data, they change nothing.
    public static func isReadOnlyOperation(_ path: String) -> Bool {
        let t = path.trimmingCharacters(in: .whitespaces)
        return ["ListSMS()", "RefreshGNSS()", "BackupConfig()", "BackupNetworkConfig()"].contains { t.hasSuffix("." + $0) }
    }
}

/// Request bodies and reply decoding for the WUSP calls. Pure: the tests
/// check every mapping without a console.
public enum WUSPRPC {
    public static let service = "WUSPService"
    /// The web's timeouts (WUSP_CONSOLE_TIMEOUT_MS and the per-call values).
    public static let getTimeout: Duration = .seconds(35)
    public static let setTimeout: Duration = .seconds(30)
    public static let mutateTimeout: Duration = .seconds(45)
    public static let modelTimeout: Duration = .seconds(95)

    static func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func params(_ list: [WUSPParam]) throws -> [[String: String]] {
        try list.map { ["path": try WUSPPaths.parameter($0.path), "value": $0.value] }
    }

    public static func getRequest(peerID: String, paths: [String]) throws -> Data {
        try encode(["peer_id": peerID, "paths": paths.map { $0.trimmingCharacters(in: .whitespaces) }])
    }

    public static func setRequest(peerID: String, params list: [WUSPParam]) throws -> Data {
        try encode(["peer_id": peerID, "params": try params(list)])
    }

    public static func operateRequest(peerID: String, command: String, inputs: [WUSPParam]) throws -> Data {
        try encode(["peer_id": peerID, "command_path": try WUSPPaths.operation(command), "input_params": try params(inputs)])
    }

    public static func addRequest(peerID: String, objectPath: String, params list: [WUSPParam]) throws -> Data {
        // Add params are leaf names relative to the new instance ("Target"),
        // as the web sends them, so only their emptiness is checked.
        let rows = list.compactMap { p -> [String: String]? in
            let path = p.path.trimmingCharacters(in: .whitespaces)
            return path.isEmpty ? nil : ["path": path, "value": p.value]
        }
        return try encode(["peer_id": peerID, "object_path": try WUSPPaths.object(objectPath), "params": rows])
    }

    public static func deleteRequest(peerID: String, paths: [String]) throws -> Data {
        try encode(["peer_id": peerID, "paths": try paths.map(WUSPPaths.delete)])
    }

    public static func supportedDMRequest(peerID: String, filters: [String] = []) throws -> Data {
        try encode(["peer_id": peerID, "account_id": "", "path_filters": filters])
    }

    // MARK: Replies (protojson, proto names; zero fields omitted)

    static func object(_ data: Data) throws -> [String: Any] {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ConsoleError.badReply }
        return o
    }

    /// The web's `normalizeWUSPResult`: `result.state` wins; without it the
    /// legacy `success` flag decides.
    public static func outcome(_ o: [String: Any], fallback: String) -> WUSPOutcome {
        let success = o["success"] as? Bool ?? false
        let result = o["result"] as? [String: Any]
        let state = (result?["state"] as? String) ?? ""
        let message = (result?["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (o["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? fallback
        switch state {
        case "success": return .success
        case "pending": return .pending
        case "error": return .failed(message)
        default: return success ? .success : .failed(message)
        }
    }

    static func paramList(_ value: Any?) -> [WUSPParam] {
        (value as? [[String: Any]] ?? []).compactMap { row in
            guard let path = row["path"] as? String else { return nil }
            let v: String
            switch row["value"] {
            case let s as String: v = s
            case let n as NSNumber: v = n.stringValue
            default: v = ""
            }
            return WUSPParam(path, v)
        }
    }

    public static func decodeSet(_ data: Data) throws -> WUSPOutcome {
        outcome(try object(data), fallback: "Set failed")
    }

    public static func decodeDelete(_ data: Data) throws -> WUSPOutcome {
        outcome(try object(data), fallback: "Delete failed")
    }

    public static func decodeGet(_ data: Data) throws -> (WUSPOutcome, [WUSPParam]) {
        let o = try object(data)
        return (outcome(o, fallback: "Get failed"), paramList(o["params"]))
    }

    public static func decodeOperate(_ data: Data) throws -> WUSPOperateReply {
        let o = try object(data)
        // Transient config blobs the web hides from the outputs.
        let hidden: Set<String> = ["Device.WUSP_OLT.Config", "Device.WUSP_OLT.Network.Config",
                                   "Device.WUSP_ONU.Config", "Device.WUSP_ONU.Network.Config"]
        var reply = WUSPOperateReply(outcome: outcome(o, fallback: "Operate failed"),
                                     outputs: paramList(o["output_params"]).filter { !hidden.contains($0.path) })
        // A modem command reports its own failure in LastCommandStatus.
        if reply.outcome == .success,
           let failed = reply.outputs.first(where: { $0.path.hasSuffix("LastCommandStatus") && $0.value == "Error" }) {
            let detail = reply.outputs.first { $0.path.hasSuffix("LastCommandOutput") }?.value ?? ""
            reply.outcome = .failed(detail.isEmpty ? failed.path : detail)
        }
        return reply
    }

    public static func decodeAdd(_ data: Data) throws -> WUSPAddReply {
        let o = try object(data)
        return WUSPAddReply(outcome: outcome(o, fallback: "Add failed"),
                            instancePath: o["instance_path"] as? String ?? "",
                            createdPaths: o["created_paths"] as? [String] ?? [])
    }

    public static func decodeSupportedDM(_ data: Data) throws -> [WUSPSupportedDMEntry] {
        let o = try object(data)
        if o["entries"] == nil, case .failed(let m) = outcome(o, fallback: ""), !m.isEmpty {
            throw ConsoleError.refused(m)
        }
        return (o["entries"] as? [[String: Any]] ?? []).compactMap { row in
            guard let path = row["path"] as? String, !path.isEmpty else { return nil }
            return WUSPSupportedDMEntry(path: path, access: row["access"] as? String ?? "",
                                        type: row["type"] as? String ?? "",
                                        isObject: row["is_object"] as? Bool ?? false)
        }
    }
}

// MARK: - Sending

extension DeviceAPI {
    public func wuspGet(peerID: String, paths: [String]) async throws -> (WUSPOutcome, [WUSPParam]) {
        let data = try await rpc(WUSPRPC.service, "SendGet", json: try WUSPRPC.getRequest(peerID: peerID, paths: paths),
                                 timeout: WUSPRPC.getTimeout)
        return try WUSPRPC.decodeGet(data)
    }

    public func wuspSet(peerID: String, params: [WUSPParam]) async throws -> WUSPOutcome {
        let data = try await rpc(WUSPRPC.service, "SendSet", json: try WUSPRPC.setRequest(peerID: peerID, params: params),
                                 timeout: WUSPRPC.setTimeout)
        return try WUSPRPC.decodeSet(data)
    }

    public func wuspOperate(peerID: String, command: String, inputs: [WUSPParam] = []) async throws -> WUSPOperateReply {
        let body = try WUSPRPC.operateRequest(peerID: peerID, command: command, inputs: inputs)
        let data = try await rpc(WUSPRPC.service, "SendOperate", json: body, timeout: WUSPRPC.mutateTimeout)
        return try WUSPRPC.decodeOperate(data)
    }

    public func wuspAdd(peerID: String, objectPath: String, params: [WUSPParam]) async throws -> WUSPAddReply {
        let body = try WUSPRPC.addRequest(peerID: peerID, objectPath: objectPath, params: params)
        let data = try await rpc(WUSPRPC.service, "SendAdd", json: body, timeout: WUSPRPC.mutateTimeout)
        return try WUSPRPC.decodeAdd(data)
    }

    public func wuspDelete(peerID: String, paths: [String]) async throws -> WUSPOutcome {
        let data = try await rpc(WUSPRPC.service, "SendDelete", json: try WUSPRPC.deleteRequest(peerID: peerID, paths: paths),
                                 timeout: WUSPRPC.mutateTimeout)
        return try WUSPRPC.decodeDelete(data)
    }

    public func wuspSupportedDM(peerID: String) async throws -> [WUSPSupportedDMEntry] {
        let data = try await rpc(WUSPRPC.service, "GetSupportedDM", json: try WUSPRPC.supportedDMRequest(peerID: peerID),
                                 timeout: WUSPRPC.modelTimeout)
        return try WUSPRPC.decodeSupportedDM(data)
    }
}
