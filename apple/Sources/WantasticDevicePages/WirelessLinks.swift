import Foundation

// Wireless links (web: components/device/links, lib/linkMetrics.ts,
// shared/store/links.ts): every point-to-point or access-point link this
// device is an end of, both ends included, from the hub
// (`TenantPortalService.GetTenantLinks`). The tenant's antenna inputs are
// saved with `SetTenantLinkAntenna`. Read when the tab opens and on
// Refresh; the web's 15 s re-read is not ported (no timers).

public struct LinkModulation: Sendable, Equatable {
    public var nx: Double
    public var name: String
    public var mcs: Int
    public var nss: Int
    public var ambiguous: Bool

    public var label: String {
        guard nx > 0 else { return "—" }
        let n = nx == nx.rounded() ? String(Int(nx)) : String(nx)
        let mod = nss >= 2 && !name.isEmpty ? name + " MIMO" : name
        return (ambiguous ? "≈" : "") + n + "x" + (mod.isEmpty ? "" : " (\(mod))")
    }
}

public struct LinkDirection: Sendable, Equatable {
    public var phyRateBps: Double = 0
    public var capacityBps: Double = 0
    public var goodputBps: Double = 0
    public var airtimePercent: Double?
    public var retries: Double?
    public var modulation: LinkModulation?
}

public struct LinkAntennaInput: Sendable, Equatable {
    public var gainDbi: Double?
    public var heightM: Double?
    public var txPowerDbm: Double?

    public init(gainDbi: Double? = nil, heightM: Double? = nil, txPowerDbm: Double? = nil) {
        self.gainDbi = gainDbi
        self.heightM = heightM
        self.txPowerDbm = txPowerDbm
    }
}

public struct LinkEnd: Sendable, Equatable {
    public var peerID = ""
    public var name = ""
    public var model = ""
    public var vendor = ""
    public var mac = ""
    public var ip = ""
    public var interface = ""
    public var role = ""
    public var managed = false
    public var stale = false
    public var signalDbm: Double?
    public var noiseDbm: Double?
    public var snrDb: Double?
    public var ccqPercent: Double?
    public var chains: [Double] = []
    public var txPowerDbm: Double?
    public var antennaGainDbi: Double?
    public var antennaGainSource = ""
    public var antenna: LinkAntennaInput?
    public var latitude: Double?
    public var longitude: Double?
    public var channelUtilization: Double?

    public var title: String {
        [name, model, mac].first { !$0.isEmpty } ?? "—"
    }
}

public struct WirelessLink: Sendable, Equatable, Identifiable {
    public var id: String
    public var local = LinkEnd()
    public var remote = LinkEnd()
    /// "confirmed", "probable", "suggested", "manual" or "one_sided".
    public var confidence = "one_sided"
    public var ssid = ""
    public var frequencyMhz: Double = 0
    public var widthMhz: Double = 0
    public var distanceM: Double?
    public var toRemote = LinkDirection()
    public var toLocal = LinkDirection()
    public var latencyAvgUs: Double?
    public var latencyLossPermille: Double?
    public var predictedRxDbm: Double?
    public var fadeMarginDb: Double?
    public var fresnelClearanceM: Double?
    public var observedAt: Date?
    public var live = false
    /// The access point's station history (hex WUSP history block).
    public var stationHistory = ""

    /// An access point with several stations: the PtMP table rather than
    /// a link card (the web's `isInfrastructureLink` keeps backbones).
    public var history: WiFiHistory? {
        stationHistory.isEmpty ? nil : WiFiHistory.decodeHex(stationHistory)
    }

    public static func signalTone(_ dbm: Double?) -> Tone {
        guard let dbm else { return .muted }
        return dbm >= -65 ? .good : (dbm >= -75 ? .warn : .bad)
    }
}

public enum WirelessLinksRPC {
    public static let service = "TenantPortalService"

    public static func listRequest(peerID: String) throws -> Data {
        try WUSPRPC.encode(["peer_id": peerID])
    }

    /// `SetTenantLinkAntenna`: the tenant's antenna gain, height and
    /// transmit power for one device; nil clears them.
    public static func antennaRequest(deviceID: String, _ input: LinkAntennaInput?) throws -> Data {
        guard let input else { return try WUSPRPC.encode(["device_id": deviceID, "clear": true]) }
        let antenna: [String: Any] = [
            "antenna_gain_dbi": input.gainDbi ?? 0, "has_antenna_gain": input.gainDbi != nil,
            "antenna_height_m": input.heightM ?? 0, "has_antenna_height": input.heightM != nil,
            "tx_power_dbm": input.txPowerDbm ?? 0, "has_tx_power": input.txPowerDbm != nil,
        ]
        return try WUSPRPC.encode(["device_id": deviceID, "antenna": antenna])
    }

    static func num(_ v: Any?) -> Double {
        switch v {
        case let n as NSNumber: return n.doubleValue.isFinite ? n.doubleValue : 0
        case let s as String: return Double(s) ?? 0
        default: return 0
        }
    }

    static func gated(_ o: [String: Any]?, _ has: String, _ key: String) -> Double? {
        o?[has] as? Bool == true ? num(o?[key]) : nil
    }

    static func str(_ v: Any?) -> String { v as? String ?? "" }

    static func antenna(_ a: [String: Any]?) -> LinkAntennaInput? {
        guard let a else { return nil }
        return LinkAntennaInput(gainDbi: gated(a, "has_antenna_gain", "antenna_gain_dbi"),
                                heightM: gated(a, "has_antenna_height", "antenna_height_m"),
                                txPowerDbm: gated(a, "has_tx_power", "tx_power_dbm"))
    }

    static func modulation(_ m: [String: Any]?) -> LinkModulation? {
        guard let m else { return nil }
        return LinkModulation(nx: num(m["nx"]), name: str(m["name"]), mcs: Int(num(m["mcs"])), nss: Int(num(m["nss"])),
                              ambiguous: m["ambiguous"] as? Bool == true)
    }

    static func direction(_ d: [String: Any]?) -> LinkDirection {
        var out = LinkDirection()
        out.phyRateBps = num(d?["phy_rate_bps"])
        out.capacityBps = num(d?["capacity_bps"])
        out.goodputBps = num(d?["goodput_bps"])
        if d?["has_airtime"] as? Bool == true {
            out.airtimePercent = d?["airtime_permille"] != nil ? num(d?["airtime_permille"]) / 10 : num(d?["airtime_percent"])
        }
        out.retries = gated(d, "has_retries", "retries")
        out.modulation = modulation(d?["modulation"] as? [String: Any])
        return out
    }

    static func end(_ e: [String: Any]?) -> LinkEnd {
        var out = LinkEnd()
        out.peerID = str(e?["peer_id"])
        out.name = str(e?["name"])
        out.model = str(e?["model"])
        out.vendor = str(e?["vendor"])
        out.mac = str(e?["mac"])
        out.ip = str(e?["ip"])
        out.interface = str(e?["interface"])
        out.role = str(e?["role"])
        out.managed = e?["managed"] as? Bool == true
        out.stale = e?["stale"] as? Bool == true
        let rf = e?["rf"] as? [String: Any]
        out.signalDbm = gated(rf, "has_signal", "signal_dbm")
        out.noiseDbm = gated(rf, "has_noise", "noise_dbm")
        out.snrDb = gated(rf, "has_snr", "snr_db")
        out.ccqPercent = gated(rf, "has_ccq", "ccq_percent")
        out.chains = (rf?["chain_dbm"] as? [Any] ?? []).map(num)
        out.txPowerDbm = gated(e, "tx_power_known", "tx_power_dbm")
        out.antennaGainDbi = gated(e, "antenna_gain_known", "antenna_gain_dbi")
        out.antennaGainSource = str(e?["antenna_gain_source"])
        out.antenna = antenna(e?["antenna"] as? [String: Any])
        if let l = e?["location"] as? [String: Any] {
            out.latitude = num(l["latitude"])
            out.longitude = num(l["longitude"])
        }
        if let u = e?["channel_utilization"], num(u) >= 0 { out.channelUtilization = num(u) }
        return out
    }

    /// `{links: [...]}` (or `{data: {links}}`).
    public static func decode(_ data: Data) throws -> [WirelessLink] {
        let o = try WUSPRPC.object(data)
        let list = (o["links"] as? [[String: Any]]) ?? ((o["data"] as? [String: Any])?["links"] as? [[String: Any]]) ?? []
        return list.enumerated().map { i, raw in
            var l = WirelessLink(id: str(raw["id"]).isEmpty ? "link-\(i)" : str(raw["id"]))
            l.local = end(raw["local"] as? [String: Any])
            l.remote = end(raw["remote"] as? [String: Any])
            l.confidence = str(raw["confidence"]).isEmpty ? "one_sided" : str(raw["confidence"])
            l.ssid = str(raw["ssid"])
            l.frequencyMhz = num(raw["frequency_mhz"])
            l.widthMhz = num(raw["width_mhz"])
            if let d = raw["distance"] as? [String: Any], d["known"] as? Bool == true { l.distanceM = num(d["meters"]) }
            l.toRemote = direction(raw["to_remote"] as? [String: Any])
            l.toLocal = direction(raw["to_local"] as? [String: Any])
            if let lat = raw["latency"] as? [String: Any], lat["known"] as? Bool == true {
                l.latencyAvgUs = num(lat["avg_us"])
                l.latencyLossPermille = num(lat["loss_permille"])
            }
            if let b = raw["budget"] as? [String: Any] {
                l.predictedRxDbm = num(b["predicted_rx_dbm"])
                l.fadeMarginDb = gated(b, "has_fade_margin", "fade_margin_db")
            }
            if let f = raw["fresnel"] as? [String: Any] { l.fresnelClearanceM = num(f["clearance_m"]) }
            l.observedAt = RouterOSRPC.timestamp(raw["observed_at"])
            l.live = raw["live"] as? Bool == true
            l.stationHistory = str(raw["station_history"])
            return l
        }
    }

    public static func decodeAntenna(_ data: Data) throws -> LinkAntennaInput? {
        let o = try WUSPRPC.object(data)
        let a = (o["antenna"] as? [String: Any]) ?? ((o["data"] as? [String: Any])?["antenna"] as? [String: Any])
        return antenna(a)
    }

    public static func rate(_ bps: Double) -> String {
        guard bps > 0 else { return "—" }
        if bps >= 1e9 { return String(format: "%.2f Gbps", bps / 1e9) }
        if bps >= 1e6 { return String(format: "%.2f Mbps", bps / 1e6) }
        return "\(Int((bps / 1e3).rounded())) kbps"
    }

    public static func distance(_ m: Double?) -> String {
        guard let m, m > 0 else { return "—" }
        return m < 1000 ? "\(Int(m.rounded())) m" : String(format: "%.2f km", m / 1000)
    }
}

extension DeviceAPI {
    public func wirelessLinks(peerID: String) async throws -> [WirelessLink] {
        let data = try await rpc(WirelessLinksRPC.service, "GetTenantLinks", json: try WirelessLinksRPC.listRequest(peerID: peerID),
                                 timeout: .seconds(20))
        return try WirelessLinksRPC.decode(data)
    }

    public func saveLinkAntenna(deviceID: String, _ input: LinkAntennaInput?) async throws -> LinkAntennaInput? {
        let data = try await rpc(WirelessLinksRPC.service, "SetTenantLinkAntenna",
                                 json: try WirelessLinksRPC.antennaRequest(deviceID: deviceID, input), timeout: .seconds(15))
        return try WirelessLinksRPC.decodeAntenna(data)
    }
}
