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
        return CellularTowerView(rat: text("rat"), band: text("band_label") ?? text("band"), pci: number(t["pci"]).map(Int.init),
                                 cellID: text("cell_id"), rsrp: number(t["rsrp"]), sinr: number(t["sinr"]),
                                 collectedAt: RouterOSRPC.timestamp(t["collected_at"]),
                                 towerDistanceM: t["geo_distance_known"] as? Bool == true ? number(t["geo_distance_m"]) : nil,
                                 history: history)
    }
}

extension DeviceAPI {
    public func cellularTower(peerID: String) async throws -> CellularTowerView? {
        let data = try await rpc(CellularTowerRPC.service, CellularTowerRPC.method, json: try CellularTowerRPC.request(peerID: peerID),
                                 timeout: .seconds(20))
        return try CellularTowerRPC.decode(data)
    }
}
