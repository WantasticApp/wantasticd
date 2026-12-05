import Foundation

// The EasyMesh tab (web: shared/components/wusp/WuspEasyMeshTab.svelte and
// DeviceWusp.svelte's EasyMesh handlers): the mesh nodes and links the
// device reports under `Device.WUSP_MeshTelemetry.`, the Wi-Fi clients,
// and the agent's operations on `EasyMesh.1.`. Opening the tab runs the
// web's control-channel probe once (SyncDeviceState, then a re-read); the
// agent pushes convergence itself, so nothing here polls.

public struct EasyMeshNode: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var name: String
    public var mac: String
    public var address: String
    public var role: String
    public var status: String
    public var hops: Int
    public var parentNode: String
    public var parentMac: String
}

public struct EasyMeshLink: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var sourceNode: String
    public var targetNode: String
    public var sourceMac: String
    public var targetMac: String
    public var type: String
    public var status: String
    public var quality: String
}

public struct EasyMeshClient: Sendable, Equatable, Identifiable {
    /// `<access point>:<associated device>` instance numbers.
    public var id: String
    public var network: String
    public var mac: String
    public var signal: String
}

public struct EasyMeshState: Sendable, Equatable {
    public static let telemetry = "Device.WUSP_MeshTelemetry."
    public static let prefix = telemetry + "EasyMesh.1."

    public var role = ""
    public var writable = false
    public var operations: [String] = []
    public var packageVersion = ""
    public var agentVersion = ""
    public var upstreamMac = ""
    public var lastStatus = ""
    public var lastMessage = ""
    public var topologyJSON = ""
    public var nodes: [EasyMeshNode] = []
    public var links: [EasyMeshLink] = []
    public var clients: [EasyMeshClient] = []

    public init() {}

    public var isController: Bool { ["controller", "cn", "central"].contains(role.lowercased()) }

    /// The web's `snapshotHasEasyMeshRecords`: an EasyMesh instance with a
    /// controller or agent role, implemented through `device.ubus`.
    public static func present(_ s: WUSPSnapshot) -> Bool {
        let roles = Set(s.values.compactMap { k, v -> String? in
            guard k.hasPrefix(telemetry + "EasyMesh."), k.hasSuffix(".Role") else { return nil }
            let inst = k.dropFirst((telemetry + "EasyMesh.").count).dropLast(".Role".count)
            guard Int(inst) != nil, ["controller", "cn", "central", "agent", "rn", "relay"]
                .contains(v.trimmingCharacters(in: .whitespaces).lowercased()) else { return nil }
            return String(inst)
        })
        return roles.contains { s.string(telemetry + "EasyMesh.\($0).Implementation")?.trimmingCharacters(in: .whitespaces) == "device.ubus" }
    }

    /// Supported when listed (`supported(...)` in the web tab).
    public func supports(_ op: String) -> Bool { operations.contains(op) }

    public var canSetMode: Bool { writable && supports("SetMode") }
    public var canApplyTopology: Bool { writable && supports("ApplyTopology") }
    public var canRemoveStation: Bool { writable && supports("RemoveStation") }

    /// The quick actions the agent offers, in the web's order.
    public static let quickActions = ["RefreshTopology", "DiscoverNeighbors", "AnnounceTopology", "RefreshRadioCapabilities"]

    static func mac(_ v: String) -> String {
        let hex = v.lowercased().filter(\.isHexDigit)
        guard hex.count == 12 else { return v.lowercased() }
        return stride(from: 0, to: 12, by: 2).map { i in
            String(hex[hex.index(hex.startIndex, offsetBy: i)..<hex.index(hex.startIndex, offsetBy: i + 2)])
        }.joined(separator: ":")
    }

    public static func from(_ s: WUSPSnapshot) -> EasyMeshState {
        var e = EasyMeshState()
        let v = { (leaf: String) in s.string(prefix + leaf) ?? "" }
        e.role = v("Role")
        e.writable = s.bool(prefix + "Writable") ?? false
        e.operations = WUSPTable.list(v("SupportedOperations"))
        e.packageVersion = v("PackageVersion")
        e.agentVersion = v("MAPAgentVersion")
        e.upstreamMac = mac(v("UpstreamMACAddress"))
        e.lastStatus = v("LastOperationStatus")
        e.lastMessage = v("LastOperationMessage")
        e.topologyJSON = v("TopologyJSON")
        let limit = { (leaf: String) -> Int in s.int(telemetry + leaf) ?? Int.max }
        var seen = Set<String>()
        e.nodes = WUSPTable.rows(s.values, telemetry + "Node.").filter { $0.instance <= limit("NodeNumberOfEntries") }.compactMap { r in
            let m = mac(r["MACAddress"] ?? "")
            if !m.isEmpty { guard seen.insert(m).inserted else { return nil } }
            return EasyMeshNode(index: r.instance, name: r["Hostname"] ?? r["NodeID"] ?? "", mac: m, address: r["Address"] ?? "",
                                role: r["Role"] ?? "", status: r["Status"] ?? "", hops: Int(r["HopCount"] ?? "") ?? 0,
                                parentNode: r["ParentNode"] ?? "", parentMac: mac(r["ParentMACAddress"] ?? ""))
        }
        e.links = WUSPTable.rows(s.values, telemetry + "Link.").filter { $0.instance <= limit("LinkNumberOfEntries") }.map { r in
            EasyMeshLink(index: r.instance, sourceNode: r["SourceNode"] ?? "", targetNode: r["TargetNode"] ?? "",
                         sourceMac: mac(r["SourceMACAddress"] ?? ""), targetMac: mac(r["TargetMACAddress"] ?? ""),
                         type: r["LinkType"] ?? "", status: r["Status"] ?? "", quality: r["SignalQuality"] ?? "")
        }
        // Wi-Fi clients: every access point's associated devices, named by
        // the SSID the access point serves.
        var ssidNames: [String: String] = [:]
        for i in s.instances("Device.WiFi.SSID.") { ssidNames["\(i)"] = s.string("Device.WiFi.SSID.\(i).Name") ?? "" }
        for ap in s.instances("Device.WiFi.AccessPoint.") {
            let ref = s.string("Device.WiFi.AccessPoint.\(ap).SSIDReference") ?? ""
            let ssid = ref.split(separator: ".").last(where: { Int($0) != nil }).map(String.init) ?? ""
            for dev in s.instances("Device.WiFi.AccessPoint.\(ap).AssociatedDevice.") {
                let p = "Device.WiFi.AccessPoint.\(ap).AssociatedDevice.\(dev)."
                let m = mac(s.string(p + "MACAddress") ?? "")
                guard !m.isEmpty else { continue }
                e.clients.append(EasyMeshClient(id: "\(ap):\(dev)", network: ssidNames[ssid] ?? "", mac: m,
                                                signal: s.string(p + "SignalStrength") ?? ""))
            }
        }
        return e
    }

    /// Each node's parent MAC: its reported parent, else the source of a
    /// link that targets it.
    public func parents() -> [String: String] {
        var byIndex: [String: EasyMeshNode] = [:]
        for n in nodes { byIndex["\(n.index)"] = n }
        func index(_ path: String) -> String {
            path.split(separator: ".").last(where: { Int($0) != nil }).map(String.init) ?? ""
        }
        var parents: [String: String] = [:]
        for n in nodes where !n.mac.isEmpty {
            let parent = !n.parentMac.isEmpty ? n.parentMac : (byIndex[index(n.parentNode)]?.mac ?? "")
            if !parent.isEmpty, parent != n.mac { parents[n.mac] = parent }
        }
        for l in links {
            let src = !l.sourceMac.isEmpty ? l.sourceMac : (byIndex[index(l.sourceNode)]?.mac ?? "")
            let dst = !l.targetMac.isEmpty ? l.targetMac : (byIndex[index(l.targetNode)]?.mac ?? "")
            if !src.isEmpty, !dst.isEmpty, src != dst, parents[dst] == nil { parents[dst] = src }
        }
        return parents
    }

    /// The topology document `ApplyTopology()` takes (the web's
    /// `topologyFromLive` with the chosen parents): strict policy, one
    /// root, depths from the root, the web's defaults for band, signal
    /// threshold and convergence timeout. nil when it has a cycle, an
    /// unknown parent or not exactly one root.
    public func topologyDocument(parents override: [String: String] = [:]) -> String? {
        guard !nodes.isEmpty, nodes.allSatisfy({ !$0.mac.isEmpty }) else { return nil }
        var parents = self.parents()
        for (k, v) in override { parents[k] = v.isEmpty ? nil : v }
        let macs = Set(nodes.map(\.mac))
        let roots = nodes.filter { parents[$0.mac] == nil }
        guard roots.count == 1 else { return nil }
        var depths: [String: Int] = [:]
        func depth(_ mac: String) -> Int? {
            var chain: [String] = []
            var seen = Set<String>()
            var cursor = mac
            var base = -1
            while true {
                if let d = depths[cursor] { base = d; break }
                guard seen.insert(cursor).inserted else { return nil }
                chain.append(cursor)
                guard let p = parents[cursor] else { break }
                guard macs.contains(p) else { return nil }
                cursor = p
            }
            for m in chain.reversed() { base += 1; depths[m] = base }
            return depths[mac]
        }
        var devices: [[String: Any]] = []
        for n in nodes {
            guard let d = depth(n.mac) else { return nil }
            devices.append(["alId": n.mac, "parentAlId": parents[n.mac] ?? "NULL", "bStaLinkBand": "6GHL", "depth": d,
                            "rssiThresh": -70, "apName": String((n.name.isEmpty ? n.mac : n.name).trimmingCharacters(in: .whitespaces).prefix(64))])
        }
        let doc: [String: Any] = ["topOptPolicy": "strict", "convTimeout": 120, "deviceArray": devices]
        guard let data = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // The operations (DeviceWusp.svelte).
    public static func applyTopology(_ json: String) -> (String, [WUSPParam]) {
        (prefix + "ApplyTopology()", [WUSPParam(prefix + "TopologyJSON", json)])
    }

    public static func removeStation(_ station: String, user: String) -> (String, [WUSPParam]) {
        (prefix + "RemoveStation()", [WUSPParam(prefix + "Station", station), WUSPParam(prefix + "User", user)])
    }

    public static func setMode(_ mode: String) -> (String, [WUSPParam]) {
        (prefix + "SetMode()", [WUSPParam(prefix + "Mode", mode)])
    }

    public static func action(_ name: String) -> String { prefix + name + "()" }

    /// Success needs the agent's own `LastOperationStatus = Success` in the
    /// outputs, as the web checks.
    public static func confirmed(_ reply: WUSPOperateReply?) -> Bool {
        guard let reply, reply.outcome.succeeded else { return false }
        return reply.outputs.contains { $0.path.hasSuffix(".LastOperationStatus") && $0.value == "Success" }
    }
}
