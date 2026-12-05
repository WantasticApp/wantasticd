import Foundation
import Testing
@testable import WantasticDevicePages

// The iPhone/iPad side of the device pages: the device-word strings, the
// Remote Desktop URI and the shared remote-access state.

@Test func iosStringsUseTheDeviceWord() {
    let mac = DeviceStrings("en")
    let phone = DeviceStrings("en", here: "iPhone")
    #expect(mac("ping.fromMac") == "From this Mac")
    #expect(phone("ping.fromMac") == "From this iPhone")
    #expect(phone("tools.mayBlock") == "Not reachable from this iPhone. Access rules or a firewall may block it.")
    #expect(phone.reason(.otherAccount("Work"))?.contains("this iPhone's VPN (Work)") == true)
    // Keys without an iOS variant are the shared text.
    #expect(phone("tools.ssh") == mac("tools.ssh"))
    // {device} stays the remote device's name.
    #expect(phone("ping.title", ["device": "office-gw"]) == "Ping office-gw")
    for lang in DeviceStrings.languages {
        let s = DeviceStrings(lang, here: "iPad")
        for key in ["ping.fromMac", "tools.unknown", "tools.otherAccount", "trace.unavailable", "vnc.noAppBody"] {
            let text = s(key)
            #expect(!text.contains("{here}"), "\(lang) \(key)")
            #expect(!text.contains("Mac"), "\(lang) \(key)")
            #expect(text.contains("iPad"), "\(lang) \(key)")
        }
    }
}

@Test(arguments: DeviceStrings.languages)
func everyIOSKeyIsTranslated(_ lang: String) throws {
    let en = try #require(deviceCatalog["en"])
    let other = try #require(deviceCatalog[lang])
    for key in en.keys where key.hasPrefix("ios.") || key.hasPrefix("key.") || key.hasPrefix("term.") || key.hasPrefix("section.") {
        #expect(other[key] != nil, "\(lang) is missing \(key)")
    }
}

@Test func rdpURIForTheWindowsAppOnIOS() {
    #expect(LaunchTargets.rdpURI(address: "10.255.0.8/32")?.absoluteString == "rdp://full%20address=s:10.255.0.8:3389")
    #expect(LaunchTargets.rdpURI(address: "10.255.0.8", port: 3390)?.absoluteString == "rdp://full%20address=s:10.255.0.8:3390")
    #expect(LaunchTargets.rdpURI(address: "fd7a::5")?.absoluteString == "rdp://full%20address=s:[fd7a::5]:3389")
    #expect(LaunchTargets.rdpURI(address: "") == nil)
    // Never a user name or password.
    #expect(LaunchTargets.rdpURI(address: "10.0.0.1")?.absoluteString.contains("username") == false)
}

/// Records every probe the check makes.
private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(String, Int)] = []
    func add(_ host: String, _ port: Int) { lock.withLock { calls.append((host, port)) } }
    var all: [(String, Int)] { lock.withLock { calls } }
}

@MainActor
@Test func toolsStateChecksOnlyTheThreePortsOnceAndOnlyWithoutAReport() async {
    let log = ProbeLog()
    let state = DeviceToolsState(probe: { host, port, _ in
        log.add(host, port)
        return port == 22
    })
    // Not reachable: no check.
    #expect(await state.runCheck(publicKey: "k1", address: "10.0.0.2/32", access: .tunnelDown) == false)
    #expect(log.all.isEmpty)
    // Reachable, no report: one check of 22, 5900, 3389 on the bare address.
    #expect(await state.runCheck(publicKey: "k1", address: "10.0.0.2/32", access: .ok))
    #expect(Set(log.all.map(\.1)) == [22, 5900, 3389])
    #expect(log.all.allSatisfy { $0.0 == "10.0.0.2" })
    #expect(state.endpoints(publicKey: "k1").map(\.kind) == [.ssh])
    // Opening it again within 10 minutes does not check again…
    #expect(await state.runCheck(publicKey: "k1", address: "10.0.0.2", access: .ok) == false)
    #expect(log.all.count == 3)
    // …but Check again does.
    #expect(await state.runCheck(publicKey: "k1", address: "10.0.0.2", access: .ok, force: true))
    #expect(log.all.count == 6)
    // A device that reports its own remote access is never checked.
    state.noteReport(RemoteAccessReport(services: [RemoteService(kind: .rdp, port: 3389, enabled: .yes, listening: true)]),
                     publicKey: "k2")
    #expect(await state.runCheck(publicKey: "k2", address: "10.0.0.3", access: .ok, force: true) == false)
    #expect(state.endpoints(publicKey: "k2").map(\.kind) == [.rdp])
    #expect(log.all.count == 6)
}

@MainActor
@Test func toolsStateForgetsChecksWhenTheTunnelReconnects() async {
    let state = DeviceToolsState(probe: { _, port, _ in port == 5900 })
    state.tunnelChanged(up: true)
    await state.runCheck(publicKey: "k", address: "10.0.0.9", access: .ok)
    #expect(state.check(publicKey: "k") != nil)
    state.tunnelChanged(up: false)
    #expect(state.check(publicKey: "k") != nil)
    state.tunnelChanged(up: true)
    #expect(state.check(publicKey: "k") == nil)
}
