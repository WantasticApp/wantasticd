import Foundation

// A read-only view of the WantasticMesh (wmeshd) state a device reports
// under `Device.WUSP_WantasticMesh.` (owner decision: native shows nodes,
// links and health from the stored WUSP data; it changes nothing). Rules
// follow the web's lib/wantasticMesh.ts (parseWantasticMesh, meshHealth).

public struct WMeshRadio: Sendable, Equatable, Identifiable {
    public var id: Int
    public var band: String
    public var channel: Int
    public var widthMhz: Int
    public var txPowerDbm: Double
    public var utilization: Double
    public var backhaul: Bool
    public var mlo: Bool
    public var mac: String
    public var iface: String
}

public struct WMeshLink: Sendable, Equatable, Identifiable {
    public var id: Int
    public var peerMac: String
    public var radio: Int
    public var signalDbm: Double
    public var ageMs: Double
    public var confidence: Double
    public var backhaul: Bool
    public var bidirectional: Bool
    public var mlo: Bool
    public var approximate: Bool
    public var txRateKbps: Double?
    public var rxRateKbps: Double?
    public var retries: Double?
    public var anomaly: Bool?
    public var degrading: Bool?

    /// The web's `meshCountedLink`.
    public var counted: Bool { backhaul && bidirectional && !approximate && confidence > 32 }
}

public struct WMeshNode: Sendable, Equatable, Identifiable {
    /// The instance number (`Node.{i}.`): node ids can repeat across
    /// stale rows, so they are not the identity.
    public var id: Int
    public var nodeID: String
    public var isSelf: Bool
    public var stale: Bool
    public var telemetryStale: Bool
    public var ageS: Double
    public var reportAgeS: Double
    public var rttUs: Double?
    /// The median round trip, when the daemon reports percentiles.
    public var rttP50Us: Double?
    public var latitude: Double?
    public var longitude: Double?
    public var radios: [WMeshRadio]
    public var links: [WMeshLink]

    /// The web's `meshRttMeasured`.
    public var rttMeasured: Bool { !stale && ageS <= 30 && reportAgeS <= 30 && (rttUs != nil || rttP50Us != nil) }
}

public struct WMeshState: Sendable, Equatable {
    public static let prefix = "Device.WUSP_WantasticMesh."

    public var installed = false
    public var enabled = false
    /// not_installed, disabled, stopped, starting, running, misconfigured.
    public var state = "not_installed"
    public var stateDetail = ""
    public var root = false
    public var networkID = ""
    public var nodeID = ""
    public var controllerID = ""
    public var controllerAddress = ""
    public var controllerAlive = false
    public var controllerRttUs: Double?
    public var uptimeS: Double = 0
    public var agentsConfigured = 0
    public var connected = false
    public var activeNodes = 0
    public var staleNodes = 0
    public var backhaulLinks = 0
    public var channelConflicts = 0
    public var rootAPConnected: Bool?
    public var backhaulSSID = ""
    public var backhaulIface = ""
    public var backhaulFrequencyMhz: Double = 0
    public var backhaulManaged = false
    public var backhaulUp = false
    public var selectedPath = ""
    public var transport = ""
    public var nodes: [WMeshNode] = []

    public init() {}

    public var running: Bool { state == "running" }

    /// nil unless the device reports wmeshd (`Installed`).
    public static func from(_ s: WUSPSnapshot) -> WMeshState? {
        guard s.values[prefix + "Installed"] != nil else { return nil }
        let text = { (k: String) in (s.values[prefix + k] ?? "").trimmingCharacters(in: .whitespaces) }
        let flag = { (k: String) in ["true", "1"].contains(text(k).lowercased()) }
        let num = { (k: String) in Double(text(k)) ?? 0 }
        let count = { (k: String, max: Int) in Swift.max(0, Swift.min(max, Int(num(k)))) }
        var m = WMeshState()
        m.installed = flag("Installed")
        m.enabled = flag("Enable")
        m.state = m.installed ? (text("Status").isEmpty ? "stopped" : text("Status")) : "not_installed"
        m.stateDetail = text("StatusDetail")
        m.root = text("Role") == "root"
        m.networkID = text("NetworkID")
        m.nodeID = text("NodeID")
        m.controllerID = text("ControllerID")
        m.controllerAddress = text("ControllerAddress")
        let live = m.running
        m.controllerAlive = live && flag("ControllerAlive")
        m.controllerRttUs = live && !m.root && num("ControllerRTT") > 0 ? num("ControllerRTT") : nil
        m.uptimeS = live ? num("Uptime") : 0
        m.agentsConfigured = Int(num("AgentsConfigured"))
        m.connected = live && flag("MeshConnected")
        m.activeNodes = live ? Int(num("ActiveNodes")) : 0
        m.staleNodes = live ? Int(num("StaleNodes")) : 0
        m.backhaulLinks = live ? Int(num("BackhaulLinks")) : 0
        m.channelConflicts = live ? Int(num("ChannelConflicts")) : 0
        if live, m.root, flag("RootAPConnectedKnown"),
           text("RootAPConnectedBasis") == "local_ap_fresh_bidirectional_backhaul_reports" {
            m.rootAPConnected = flag("RootAPConnected")
        }
        m.backhaulSSID = text("Backhaul.SSID")
        m.backhaulIface = text("Backhaul.Interface")
        m.backhaulFrequencyMhz = num("Backhaul.Frequency")
        m.backhaulManaged = flag("Backhaul.Managed")
        m.backhaulUp = flag("Backhaul.Up")
        m.selectedPath = live ? text("Backhaul.SelectedPath") : ""
        m.transport = live ? text("Transport") : ""
        guard live else { return m }
        for i in stride(from: 1, through: count("NodeNumberOfEntries", 64), by: 1) {
            let b = "Node.\(i)."
            let id = text(b + "ID")
            guard !id.isEmpty else { continue }
            let radios = (0..<count(b + "RadioNumberOfEntries", 8)).map { r -> WMeshRadio in
                let p = b + "Radio.\(r + 1)."
                return WMeshRadio(id: r + 1, band: text(p + "Band"), channel: Int(num(p + "Channel")), widthMhz: Int(num(p + "Width")),
                                  txPowerDbm: num(p + "TxPower"), utilization: num(p + "Utilization"), backhaul: flag(p + "Backhaul"),
                                  mlo: flag(p + "MLO"), mac: EasyMeshState.mac(text(p + "MAC")), iface: text(p + "Interface"))
            }
            let links = (0..<count(b + "LinkNumberOfEntries", 32)).compactMap { l -> WMeshLink? in
                let p = b + "Link.\(l + 1)."
                let peer = text(p + "PeerMAC").lowercased()
                guard !peer.isEmpty else { return nil }
                let telemetry = flag(p + "HasTelemetry")
                let health = s.values[prefix + p + "Anomaly"] != nil
                return WMeshLink(id: l + 1, peerMac: peer, radio: Int(num(p + "Radio")), signalDbm: num(p + "SignalStrength"),
                                 ageMs: num(p + "Age"), confidence: num(p + "Confidence"), backhaul: flag(p + "Backhaul"),
                                 bidirectional: flag(p + "Bidirectional"), mlo: flag(p + "MLO"), approximate: flag(p + "Approximate"),
                                 txRateKbps: telemetry ? num(p + "TxRate") : nil, rxRateKbps: telemetry ? num(p + "RxRate") : nil,
                                 retries: telemetry ? num(p + "Retransmissions") : nil,
                                 anomaly: health ? flag(p + "Anomaly") : nil, degrading: health ? flag(p + "Degrading") : nil)
            }
            let stale = flag(b + "Stale")
            let fix = flag(b + "HasFix")
            m.nodes.append(WMeshNode(id: i, nodeID: id, isSelf: flag(b + "Self"), stale: stale, telemetryStale: flag(b + "TelemetryStale"),
                                     ageS: num(b + "Age"), reportAgeS: num(b + "ReportAge"),
                                     rttUs: !stale && num(b + "RTT") > 0 ? num(b + "RTT") : nil,
                                     rttP50Us: !stale && num(b + "RTTP50") > 0 ? num(b + "RTTP50") : nil,
                                     latitude: fix ? num(b + "Latitude") : nil, longitude: fix ? num(b + "Longitude") : nil,
                                     radios: radios, links: links))
        }
        return m
    }

    /// Relays as the root sees them.
    public var relays: [WMeshNode] { root ? nodes.filter { $0.nodeID != nodeID } : [] }

    public enum Health: String, Sendable {
        case unknown, noRelays, waiting, relaysSilent, verified, sameAp, reporting, rootSilent, rootAnswers, rootAnswersBackhaulDown
    }

    /// The web's `meshHealth`: what can honestly be said about the mesh.
    public func health(snapshotStale: Bool = false) -> (state: Health, tone: Tone, count: Int) {
        if snapshotStale || !running { return (.unknown, .muted, 0) }
        if !root {
            if !controllerAlive { return (.rootSilent, .bad, 0) }
            if backhaulManaged && !backhaulUp { return (.rootAnswersBackhaulDown, .warn, 0) }
            return (.rootAnswers, .good, 0)
        }
        let relays = self.relays
        if relays.isEmpty { return agentsConfigured > 0 ? (.waiting, .warn, 0) : (.noRelays, .muted, 0) }
        let silent = relays.filter(\.stale).count
        if silent > 0 || staleNodes > 0 { return (.relaysSilent, .bad, max(silent, staleNodes)) }
        if relays.allSatisfy({ !$0.telemetryStale && $0.reportAgeS <= 30 && $0.rttMeasured }) { return (.verified, .good, 0) }
        return (sharedBackhaulAP != nil ? .sameAp : .reporting, .warn, 0)
    }

    /// The web's `meshSharedBackhaulAp`: every relay's counted links meet
    /// at one access point.
    public var sharedBackhaulAP: String? {
        let relays = self.relays
        guard running, relays.count >= 2, !relays.contains(where: { $0.stale || $0.telemetryStale }) else { return nil }
        let peers = relays.map { $0.links.filter(\.counted).map { EasyMeshState.mac($0.peerMac) } }
        guard !peers.contains(where: \.isEmpty) else { return nil }
        return peers[0].first { mac in peers.allSatisfy { $0.contains(mac) } }
    }
}
