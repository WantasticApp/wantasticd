import Compression
import Foundation
import WantasticKit

// Device-recorded history for the charts (DEVICE_PARITY.md):
//
// - Wi-Fi: Device.WUSP_WiFiTelemetry.Radio.{i}.History and Station.{i}.History
//   carry a "History block v1" in hex, which the agent records on the device.
//   Format: internal/wusp/wifi_telemetry.go; the web decoder is
//   lib/wuspWiFiTelemetry.ts (decodeWiFiHistoryPayload), mirrored here rule
//   for rule.
// - Cellular: TenantPortalService.GetTenantCellularTower returns the hub's
//   stored signal history of a cellular device.
//
// Both are read with the data the page already loads (or one call when the
// cellular tab opens): nothing polls.

public enum WiFiMetric: Int, Sendable, CaseIterable {
    case signal = 1, noise, txRate, rxRate, downlink, uplink, expectedThroughput, latencyAvg, latencyLoss,
         latencyJitter, stationCount, channelUtilization, distance, txRetries, latencyMax
}

public struct WiFiHistory: Sendable, Equatable {
    public struct Sample: Sendable, Equatable {
        public var time: Date
        public var values: [Int: Double]
    }

    public static let depth = 30
    static let maxSeries = 16
    static let maxBlock = 4096
    static let maxVarint = 10
    static let maxPlain = 2 + maxSeries + depth * maxVarint * (1 + maxSeries) + maxSeries * ((depth + 7) / 8) + 2 * maxVarint
    static let minTime: UInt64 = 946_684_800
    static let maxTime: UInt64 = 7_258_118_400

    public var samples: [Sample]

    /// One metric over time; absent samples are skipped (the web's nulls).
    /// dBm metrics use 0 for "unknown"; latency is 0 when nothing answered.
    public func series(_ metric: WiFiMetric) -> [(time: Date, value: Double)] {
        samples.compactMap { s -> (Date, Double)? in
            guard let v = s.values[metric.rawValue], v.isFinite else { return nil }
            switch metric {
            case .signal, .noise, .expectedThroughput, .distance:
                if v == 0 { return nil }
            case .latencyAvg, .latencyMax, .latencyJitter:
                let loss = s.values[WiFiMetric.latencyLoss.rawValue]
                if v <= 0 && (loss == nil || loss! >= 1000) { return nil }
            default: break
            }
            return (s.time, v)
        }
    }

    /// A hex History value; nil when it is malformed, empty when blank.
    public static func decodeHex(_ hex: String) -> WiFiHistory? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { return WiFiHistory(samples: []) }
        guard clean.count % 2 == 0, clean.count <= maxBlock * 2 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let b = UInt8(clean[index..<next], radix: 16) else { return nil }
            bytes.append(b)
            index = next
        }
        return decodeBlock(bytes)
    }

    /// "WH", version 1, flags (bit 0: raw DEFLATE), payload.
    static func decodeBlock(_ data: [UInt8]) -> WiFiHistory? {
        if data.isEmpty { return WiFiHistory(samples: []) }
        guard data.count >= 4, data.count <= maxBlock, data[0] == 0x57, data[1] == 0x48, data[2] == 1 else { return nil }
        var payload = Array(data[4...])
        if data[3] & 1 != 0 {
            guard let inflated = inflateRaw(payload) else { return nil }
            payload = inflated
        }
        return decodePayload(payload).map { WiFiHistory(samples: $0) }
    }

    /// Raw DEFLATE (RFC 1951; Compression's ZLIB is raw DEFLATE), bounded.
    static func inflateRaw(_ input: [UInt8]) -> [UInt8]? {
        guard !input.isEmpty else { return nil }
        var out = [UInt8](repeating: 0, count: maxPlain + 1)
        let n = input.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                compression_decode_buffer(dst.baseAddress!, dst.count, src.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0, n <= maxPlain else { return nil }
        return Array(out[0..<n])
    }

    /// The web's decodeWiFiHistoryPayload.
    static func decodePayload(_ r: [UInt8]) -> [Sample]? {
        var offset = 0
        func uvarint() -> UInt64? {
            var x: UInt64 = 0
            var s: UInt64 = 0
            for i in 0..<maxVarint {
                guard offset + i < r.count else { return nil }
                let b = r[offset + i]
                if b < 0x80 {
                    if i == maxVarint - 1 && b > 1 { return nil }
                    offset += i + 1
                    return x | (UInt64(b) << s)
                }
                x |= UInt64(b & 0x7f) << s
                s += 7
            }
            return nil
        }
        func varint() -> Int64? {
            guard let ux = uvarint() else { return nil }
            var x = Int64(bitPattern: ux >> 1)
            if ux & 1 != 0 { x = ~x }
            return x
        }
        guard let count = uvarint(), let seriesCount = uvarint() else { return nil }
        guard count > 0, count <= UInt64(depth), seriesCount <= UInt64(maxSeries), UInt64(r.count - offset) >= seriesCount else { return nil }
        let n = Int(count)
        let series = Array(r[offset..<(offset + Int(seriesCount))])
        offset += series.count
        for i in series.indices where series[i] == 0 || (i > 0 && series[i] <= series[i - 1]) { return nil }
        var samples: [Sample] = []
        var ts: UInt64 = 0
        for i in 0..<n {
            guard let v = uvarint() else { return nil }
            ts = i == 0 ? v : ts &+ v
            guard ts >= minTime, ts <= maxTime else { return nil }
            samples.append(Sample(time: Date(timeIntervalSince1970: TimeInterval(ts)), values: [:]))
        }
        let bitmapLen = (n + 7) / 8
        for id in series {
            guard r.count - offset >= bitmapLen else { return nil }
            let bitmap = Array(r[offset..<(offset + bitmapLen)])
            offset += bitmapLen
            var prev: Int64 = 0
            for i in 0..<n where bitmap[i >> 3] & (1 << UInt8(i & 7)) != 0 {
                guard let delta = varint() else { return nil }
                prev = prev &+ delta
                samples[i].values[Int(id)] = Double(prev)
            }
        }
        guard offset == r.count else { return nil }
        return samples
    }
}

/// The Wi-Fi telemetry rows that carry history, from the snapshot.
public struct WiFiHistoryRows: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        public var history: WiFiHistory
    }

    public static let prefix = "Device.WUSP_WiFiTelemetry."
    public var radios: [Row] = []
    public var stations: [Row] = []

    public var isEmpty: Bool { radios.isEmpty && stations.isEmpty }

    public static func from(_ s: WUSPSnapshot) -> WiFiHistoryRows {
        var r = WiFiHistoryRows()
        for i in s.instances(prefix + "Radio.").prefix(16) {
            let p = prefix + "Radio.\(i)."
            guard let hex = s.string(p + "History"), let h = WiFiHistory.decodeHex(hex), !h.samples.isEmpty else { continue }
            let name = s.string(p + "Alias") ?? s.string(p + "Interface") ?? "radio\(i)"
            let channel = s.string(p + "Channel").map { " · ch \($0)" } ?? ""
            r.radios.append(Row(id: p, name: name + channel, history: h))
        }
        for i in s.instances(prefix + "Station.").prefix(128) {
            let p = prefix + "Station.\(i)."
            guard let hex = s.string(p + "History"), let h = WiFiHistory.decodeHex(hex), !h.samples.isEmpty else { continue }
            let mac = (s.string(p + "MACAddress") ?? "").lowercased()
            let name = s.string(p + "Alias") ?? s.string(p + "HostName") ?? (mac.isEmpty ? "station \(i)" : mac)
            r.stations.append(Row(id: p, name: name, history: h))
        }
        return r
    }
}

// MARK: - Cellular signal history (GetTenantCellularTower)

public struct CellularSignalSample: Sendable, Equatable {
    public var time: Date
    public var rsrp: Double?
    public var rsrq: Double?
    public var sinr: Double?
    public var rssi: Double?
    public var pci: Int
    public var cellID: String
    public var band: String
}

public struct CellularTowerView: Sendable, Equatable {
    public var rat: String?
    public var band: String?
    public var pci: Int?
    public var cellID: String?
    public var rsrp: Double?
    public var sinr: Double?
    public var collectedAt: Date?
    public var towerDistanceM: Double?
    public var history: [CellularSignalSample]
    // The tower card (web: CellularTowerCard.svelte, lib/cellularTower.ts).
    public var operatorName: String?
    public var mcc: Int?
    public var mnc: Int?
    public var tac: Int?
    public var earfcn: Int?
    public var nrMode: String?
    public var rsrq: Double?
    public var rssi: Double?
    public var modem: String?
    public var carriers: [TowerCarrier] = []
    public var neighbors: [CellularNeighbor] = []
    /// The serving tower's position (from the hub's cell lookup).
    public var tower: CellularPlace?
    /// The device's own position (GNSS or reported).
    public var device: CellularPlace?
    /// Distance from timing advance, with its uncertainty.
    public var timingAdvanceM: Double?
    public var timingAdvancePlusMinusM: Double?
    public var bearingDeg: Double?
    public var towerLookupStatus: String?
}

public struct CellularPlace: Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public var accuracyM: Double
    public var source: String
}

public struct TowerCarrier: Sendable, Equatable, Identifiable {
    public var id: Int
    public var role: String
    public var rat: String
    public var band: String
    public var earfcn: Int
    public var pci: Int
    public var bandwidth: String
    public var rsrp: Double?
    public var rsrq: Double?
    public var sinr: Double?
}

public struct CellularNeighbor: Sendable, Equatable, Identifiable {
    public var id: Int
    public var rat: String
    public var relation: String
    public var frequency: Int
    public var pci: Int
    public var rsrp: Double?
    public var rsrq: Double?
}

extension CellularTowerView {
    static func rangeRAT(_ rat: String) -> String {
        let r = rat.uppercased()
        if r.hasPrefix("NR") || r.hasPrefix("5G") { return "NR" }
        if r.hasPrefix("LTE") || r.hasPrefix("4G") { return "LTE" }
        return ""
    }

    static func measured(_ v: Double?) -> Double? {
        guard let v, v.isFinite, v >= -155, v <= -30 else { return nil }
        return v
    }

    /// Great-circle distance and bearing between two places.
    public static func direction(from a: CellularPlace, to b: CellularPlace) -> (bearing: Double, meters: Double)? {
        let rad = Double.pi / 180
        let f1 = a.latitude * rad, f2 = b.latitude * rad
        let dl = (b.longitude - a.longitude) * rad
        let h = pow(sin((f2 - f1) / 2), 2) + cos(f1) * cos(f2) * pow(sin(dl / 2), 2)
        let m = 2 * 6_371_008.8 * asin(sqrt(min(1, max(0, h))))
        guard m >= 1 else { return nil }
        let y = sin(dl) * cos(f2)
        let x = cos(f1) * sin(f2) - sin(f1) * cos(f2) * cos(dl)
        let deg = atan2(y, x) / rad
        return ((deg.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360), m)
    }

    /// The web's `neighborDistanceRange`: how far a same-channel neighbour
    /// cell may be, scaled from the serving cell's known distance by the
    /// signal difference (±10 dB). nil when it can't be estimated.
    public func neighborRange(_ n: CellularNeighbor) -> ClosedRange<Double>? {
        let reported = Self.rangeRAT(rat ?? "")
        let nsa = reported == "NR" && (nrMode ?? "").lowercased() == "nonstandalone"
        let r = nsa ? "LTE" : reported
        let primary = carriers.first { Self.rangeRAT($0.rat) == r && ($0.role.uppercased() == "PCC" || carriers.count == 1) }
        let channel = primary?.earfcn ?? earfcn ?? 0
        guard !r.isEmpty, channel > 0, let rsrp = Self.measured(primary?.rsrp ?? (nsa ? nil : self.rsrp)) else { return nil }
        let geo: (bearing: Double, meters: Double)? = device.flatMap { d in tower.flatMap { Self.direction(from: d, to: $0) } }
        let uncertainty = (device?.accuracyM ?? 0) + (tower?.accuracyM ?? 0)
        let accurate = geo.map { uncertainty < $0.meters / 2 } ?? false
        guard let meters = accurate ? geo?.meters : timingAdvanceM,
              let error = accurate ? uncertainty : timingAdvancePlusMinusM,
              meters >= 50, error >= 0, error < meters / 2 else { return nil }
        guard Self.rangeRAT(n.rat) == r, n.frequency == channel, n.pci != (primary?.pci ?? pci ?? -1),
              let nr = Self.measured(n.rsrp) else { return nil }
        let delta = rsrp - nr
        guard abs(delta) <= 25 else { return nil }
        let low = delta - 10, high = delta + 10
        let lo = (meters - error) * pow(10, low / (low < 0 ? 20 : 40))
        let hi = (meters + error) * pow(10, high / (high > 0 ? 20 : 40))
        return lo <= hi ? lo...hi : nil
    }
}

public enum CellularTowerRPC {
    public static let service = "TenantPortalService"
    public static let method = "GetTenantCellularTower"

    public static func request(peerID: String) throws -> Data {
        try WUSPRPC.encode(["peer_id": peerID])
    }

    static func number(_ v: Any?) -> Double? {
        switch v {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s)
        default: return nil
        }
    }

    /// `{tower: CellularTowerView}`; protojson omits zero values.
    public static func decode(_ data: Data) throws -> CellularTowerView? {
        let o = try WUSPRPC.object(data)
        guard let t = o["tower"] as? [String: Any] else { return nil }
        func text(_ k: String) -> String? {
            switch t[k] {
            case let s as String: return s.isEmpty ? nil : s
            case let n as NSNumber: return n.stringValue
            default: return nil
            }
        }
        let history = (t["history"] as? [[String: Any]] ?? []).compactMap { h -> CellularSignalSample? in
            guard let seconds = number(h["time"]), seconds > 0 else { return nil }
            return CellularSignalSample(time: Date(timeIntervalSince1970: seconds), rsrp: number(h["rsrp"]),
                                        rsrq: number(h["rsrq"]), sinr: number(h["sinr"]), rssi: number(h["rssi"]),
                                        pci: Int(number(h["pci"]) ?? 0), cellID: (h["cell_id"] as? String) ?? number(h["cell_id"]).map { String(Int64($0)) } ?? "",
                                        band: h["band"] as? String ?? "")
        }.sorted { $0.time < $1.time }
        var view = CellularTowerView(rat: text("rat"), band: text("band_label") ?? text("band"), pci: number(t["pci"]).map(Int.init),
                                     cellID: text("cell_id"), rsrp: number(t["rsrp"]), sinr: number(t["sinr"]),
                                     collectedAt: RouterOSRPC.timestamp(t["collected_at"]),
                                     towerDistanceM: t["geo_distance_known"] as? Bool == true ? number(t["geo_distance_m"]) : nil,
                                     history: history)
        let int = { (k: String) -> Int? in number(t[k]).map { Int($0) }.flatMap { $0 == 0 ? nil : $0 } }
        view.operatorName = text("operator")
        view.mcc = int("mcc")
        view.mnc = number(t["mnc"]).map { Int($0) }
        view.tac = int("tac") ?? int("lac")
        view.earfcn = int("earfcn")
        view.nrMode = text("nr_mode")
        view.rsrq = number(t["rsrq"])
        view.rssi = number(t["rssi"])
        view.modem = text("modem")
        view.towerLookupStatus = text("tower_lookup_status")
        view.carriers = (t["carriers"] as? [[String: Any]] ?? []).enumerated().map { i, c in
            TowerCarrier(id: i, role: c["role"] as? String ?? "", rat: c["rat"] as? String ?? "", band: c["band"] as? String ?? "",
                            earfcn: Int(number(c["earfcn"]) ?? 0), pci: Int(number(c["pci"]) ?? 0), bandwidth: c["bandwidth"] as? String ?? "",
                            rsrp: number(c["rsrp"]), rsrq: number(c["rsrq"]), sinr: number(c["sinr"]))
        }
        view.neighbors = (t["neighbors"] as? [[String: Any]] ?? []).enumerated().map { i, n in
            CellularNeighbor(id: i, rat: n["rat"] as? String ?? "", relation: n["relation"] as? String ?? "",
                             frequency: Int(number(n["frequency"]) ?? 0), pci: Int(number(n["pci"]) ?? 0),
                             rsrp: number(n["rsrp"]), rsrq: number(n["rsrq"]))
        }
        if t["tower_known"] as? Bool == true, let lat = number(t["tower_latitude"]), let lon = number(t["tower_longitude"]) {
            view.tower = CellularPlace(latitude: lat, longitude: lon, accuracyM: number(t["tower_accuracy_m"]) ?? 0,
                                       source: t["tower_source"] as? String ?? "")
        }
        if t["device_location_known"] as? Bool == true, let lat = number(t["device_latitude"]), let lon = number(t["device_longitude"]) {
            view.device = CellularPlace(latitude: lat, longitude: lon, accuracyM: 0, source: t["device_location_source"] as? String ?? "")
        }
        if t["ta_distance_known"] as? Bool == true {
            view.timingAdvanceM = number(t["ta_distance_m"])
            view.timingAdvancePlusMinusM = number(t["ta_plus_minus_m"])
        }
        if t["geo_distance_known"] as? Bool == true { view.bearingDeg = number(t["bearing_deg"]) }
        return view
    }
}

extension DeviceAPI {
    public func cellularTower(peerID: String) async throws -> CellularTowerView? {
        let data = try await rpc(CellularTowerRPC.service, CellularTowerRPC.method, json: try CellularTowerRPC.request(peerID: peerID),
                                 timeout: .seconds(20))
        return try CellularTowerRPC.decode(data)
    }
}
