import MapKit
import SwiftUI
import WantasticDevicePages
import WantasticKit

// The serving cell (web: CellularTowerCard.svelte, CellularTowerMap.svelte):
// operator and cell identity, the carriers, the tower and the device on a
// map (MapKit) with the distance and bearing, and the neighbour cells with
// their estimated distance range. All from GetTenantCellularTower.

struct CellTowerCard: View {
    let tower: CellularTowerView
    let d: DeviceStrings

    var body: some View {
        MacSection(d("p2.tower.title")) {
            let ident: [(String, String)] = [
                (d("p2.tower.operator"), [tower.operatorName, tower.mcc.map { "MCC \($0)" }, tower.mnc.map { "MNC \($0)" }].compactMap { $0 }.joined(separator: " · ")),
                (d("p2.tower.cell"), [tower.rat, tower.band, tower.cellID.map { "Cell \($0)" }, tower.pci.map { "PCI \($0)" },
                                      tower.tac.map { "TAC \($0)" }, tower.earfcn.map { "EARFCN \($0)" }].compactMap { $0 }.joined(separator: " · ")),
                (d("p2.tower.signal"), [tower.rsrp.map { "RSRP " + fmt($0, "dBm") }, tower.rsrq.map { "RSRQ " + fmt($0, "dB") },
                                        tower.sinr.map { "SINR " + fmt($0, "dB") }, tower.rssi.map { "RSSI " + fmt($0, "dBm") }].compactMap { $0 }.joined(separator: " · ")),
                (d("p2.tower.distance"), distanceText),
                (d("p2.tower.modem"), tower.modem ?? ""),
            ].filter { !$0.1.isEmpty }
            ForEach(ident, id: \.0) { ValueRow(label: $0.0, value: $0.1) }
            if let place = tower.tower {
                TowerMap(tower: place, device: tower.device, d: d)
                    .frame(height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(14)
                if !place.source.isEmpty {
                    Text(d("p2.tower.source", ["source": place.source]) + (place.accuracyM > 0 ? " · ±" + WirelessLinksRPC.distance(place.accuracyM) : ""))
                        .font(.caption).foregroundStyle(WTColor.textSecondary).padding([.horizontal, .bottom], 14)
                }
            } else if let status = tower.towerLookupStatus, !status.isEmpty {
                Text(d("p2.tower.noPosition", ["status": status])).font(.caption).foregroundStyle(WTColor.textSecondary).padding(14)
            }
            if !tower.carriers.isEmpty {
                RowDivider()
                Text(d("p2.tower.carriers")).font(.subheadline.weight(.semibold)).padding(.horizontal, 14).padding(.top, 8)
                ForEach(tower.carriers) { c in
                    ValueRow(label: [c.role, c.rat, c.band].filter { !$0.isEmpty }.joined(separator: " · "),
                             value: [c.pci > 0 ? "PCI \(c.pci)" : "", c.bandwidth, c.rsrp.map { fmt($0, "dBm") } ?? "",
                                     c.sinr.map { "SINR " + fmt($0, "dB") } ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                }
            }
            if !tower.neighbors.isEmpty {
                RowDivider()
                Text(d("p2.tower.neighbors", ["n": "\(tower.neighbors.count)"])).font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).padding(.top, 8)
                ForEach(tower.neighbors) { n in
                    let range = tower.neighborRange(n)
                    ValueRow(label: [n.rat, "PCI \(n.pci)", n.frequency > 0 ? "\(n.frequency)" : "", n.relation].filter { !$0.isEmpty }.joined(separator: " · "),
                             value: [n.rsrp.map { fmt($0, "dBm") } ?? "", n.rsrq.map { "RSRQ " + fmt($0, "dB") } ?? "",
                                     range.map { d("p2.tower.range", ["min": WirelessLinksRPC.distance($0.lowerBound), "max": WirelessLinksRPC.distance($0.upperBound)]) } ?? ""]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                }
            }
        }
    }

    private var distanceText: String {
        if let m = tower.towerDistanceM {
            return WirelessLinksRPC.distance(m) + (tower.bearingDeg.map { " · \(Int($0.rounded()))°" } ?? "")
        }
        if let ta = tower.timingAdvanceM {
            return d("p2.tower.ta", ["d": WirelessLinksRPC.distance(ta), "pm": WirelessLinksRPC.distance(tower.timingAdvancePlusMinusM ?? 0)])
        }
        return ""
    }
}

struct TowerMap: View {
    let tower: CellularPlace
    let device: CellularPlace?
    let d: DeviceStrings

    var body: some View {
        let t = CLLocationCoordinate2D(latitude: tower.latitude, longitude: tower.longitude)
        Map(initialPosition: position(t)) {
            Marker(d("p2.tower.tower"), systemImage: "antenna.radiowaves.left.and.right", coordinate: t).tint(.orange)
            if tower.accuracyM > 0 {
                MapCircle(center: t, radius: tower.accuracyM).foregroundStyle(.orange.opacity(0.12)).stroke(.orange.opacity(0.5), lineWidth: 1)
            }
            if let device {
                let p = CLLocationCoordinate2D(latitude: device.latitude, longitude: device.longitude)
                Marker(d("p2.tower.device"), systemImage: "wifi.router", coordinate: p).tint(.blue)
                MapPolyline(coordinates: [p, t]).stroke(.blue.opacity(0.7), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            }
        }
        .mapStyle(.standard(pointsOfInterest: .excludingAll))
        .accessibilityLabel(d("p2.tower.mapLabel"))
    }

    private func position(_ t: CLLocationCoordinate2D) -> MapCameraPosition {
        guard let device else {
            return .region(MKCoordinateRegion(center: t, latitudinalMeters: max(2000, tower.accuracyM * 4), longitudinalMeters: max(2000, tower.accuracyM * 4)))
        }
        let minLat = min(t.latitude, device.latitude), maxLat = max(t.latitude, device.latitude)
        let minLon = min(t.longitude, device.longitude), maxLon = max(t.longitude, device.longitude)
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max(0.01, (maxLat - minLat) * 1.6), longitudeDelta: max(0.01, (maxLon - minLon) * 1.6))
        return .region(MKCoordinateRegion(center: center, span: span))
    }
}

/// The device's own GNSS fix on a map (web: WuspGnssCard / WuspGnssMap).
public struct GNSSMapCard: View {
    let latitude: Double
    let longitude: Double
    let source: String?
    let d: DeviceStrings

    public init(latitude: Double, longitude: Double, source: String?, d: DeviceStrings) {
        self.latitude = latitude
        self.longitude = longitude
        self.source = source
        self.d = d
    }

    public var body: some View {
        let c = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        MacSection(d("p2.gnss.title")) {
            ValueRow(label: d("p2.gnss.coordinates"), value: String(format: "%.5f, %.5f", latitude, longitude), mono: true)
            if let source, !source.isEmpty { ValueRow(label: d("p2.gnss.source"), value: source) }
            Map(initialPosition: .region(MKCoordinateRegion(center: c, latitudinalMeters: 800, longitudinalMeters: 800))) {
                Marker(d("p2.tower.device"), systemImage: "location.fill", coordinate: c)
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll))
            .frame(height: 200)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .padding(14)
        }
    }
}
