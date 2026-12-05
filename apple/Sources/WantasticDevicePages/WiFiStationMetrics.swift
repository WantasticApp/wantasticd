import Foundation

// Per-station Wi-Fi metrics (web: WuspWiFiStationDetail.svelte and
// lib/wuspWiFiTelemetry.ts `Station` rows): what the access point last
// measured for each client under `Device.WUSP_WiFiTelemetry.Station.{i}.`.
// Values out of range are dropped, as the web's `num(min, max)` does.

public struct WiFiStationMetrics: Sendable, Equatable, Identifiable {
    /// The instance number; the MAC can repeat in merged snapshots.
    public var id: Int
    public var mac: String
    public var ip: String
    public var interface: String
    public var source: String
    public var signal: Double?
    public var noise: Double?
    public var snr: Double?
    /// kbps.
    public var txRate: Double?
    public var rxRate: Double?
    public var expectedThroughput: Double?
    public var downlink: Double?
    public var uplink: Double?
    public var bytesSent: Double?
    public var bytesReceived: Double?
    public var retransmissions: Double?
    /// Seconds.
    public var connectedTime: Double?
    /// Milliseconds.
    public var inactiveTime: Double?
    /// Metres, only when the device estimated it (FSPL).
    public var distance: Double?
    /// Microseconds; only when at least one probe answered.
    public var latencyAverage: Double?
    public var latencyMaximum: Double?
    public var latencyJitter: Double?
    public var loss: Double?
    public var history: WiFiHistory?

    static let prefix = "Device.WUSP_WiFiTelemetry.Station."
    static let maxKbps = 100_000_000.0
    static let maxCounter = 9.0e18
    static let maxMicros = 60_000_000.0

    public static func list(_ s: WUSPSnapshot) -> [WiFiStationMetrics] {
        let limit = s.int("Device.WUSP_WiFiTelemetry.StationNumberOfEntries") ?? Int.max
        var seen = Set<String>()
        var out: [WiFiStationMetrics] = []
        for row in WUSPTable.rows(s.values, prefix) where row.instance <= limit && out.count < 256 {
            func num(_ k: String, _ lo: Double, _ hi: Double) -> Double? {
                guard let v = WUSPTable.number(row[k]), v >= lo, v <= hi else { return nil }
                return v
            }
            let dbm = { (k: String) -> Double? in num(k, -150, 0).flatMap { $0 == 0 ? nil : $0 } }
            let mac = String((row["MACAddress"] ?? "").prefix(17)).lowercased()
            guard seen.insert(mac.isEmpty ? "#\(row.instance)" : mac).inserted else { continue }
            let success = num("LatencySuccessCount", 0, 1e6) ?? 0
            let lost = num("LatencyLostCount", 0, 1e6) ?? 0
            let probe = { (k: String) -> Double? in success > 0 ? num(k, 0, maxMicros) : nil }
            let method = row["DistanceMethod"] ?? "none"
            let distance = num("EstimatedDistance", 0, 1e6)
            out.append(WiFiStationMetrics(
                id: row.instance, mac: mac, ip: row["IPAddress"] ?? "", interface: row["Interface"] ?? "", source: row["Source"] ?? "",
                signal: dbm("SignalStrength"), noise: dbm("Noise"), snr: num("SNR", -50, 150).flatMap { $0 == 0 ? nil : $0 },
                txRate: num("TxRate", 0, maxKbps), rxRate: num("RxRate", 0, maxKbps),
                expectedThroughput: num("ExpectedThroughput", 1, maxKbps), downlink: num("DownlinkThroughput", 0, maxKbps),
                uplink: num("UplinkThroughput", 0, maxKbps), bytesSent: num("BytesSent", 0, maxCounter),
                bytesReceived: num("BytesReceived", 0, maxCounter), retransmissions: num("Retransmissions", 0, maxCounter),
                connectedTime: num("ConnectedTime", 0, 1e10), inactiveTime: num("InactiveTime", 0, 1e12),
                distance: method == "fspl" && (distance ?? 0) > 0 ? distance : nil,
                latencyAverage: probe("LatencyAverage"), latencyMaximum: probe("LatencyMaximum"), latencyJitter: probe("LatencyJitter"),
                loss: success + lost > 0 ? lost / (success + lost) : nil,
                history: (row["History"]).flatMap { $0.isEmpty ? nil : WiFiHistory.decodeHex($0) }))
        }
        return out
    }

    public static func kbps(_ v: Double?) -> String {
        guard let v else { return "—" }
        if v >= 1_000_000 { return String(format: "%.2f Gbps", v / 1_000_000) }
        if v >= 1000 { return String(format: "%.1f Mbps", v / 1000) }
        return "\(Int(v.rounded())) kbps"
    }

    public static func micros(_ v: Double?) -> String {
        guard let v else { return "—" }
        return v >= 1000 ? String(format: "%.1f ms", v / 1000) : "\(Int(v.rounded())) µs"
    }

    public static func duration(_ seconds: Double?) -> String {
        guard let s = seconds, s >= 0 else { return "—" }
        let d = Int(s) / 86_400, h = (Int(s) % 86_400) / 3600, m = (Int(s) % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return m > 0 ? "\(m)m" : "\(Int(s))s"
    }
}
