import Foundation
import os
import Testing
import WantasticControl
import WantasticTunnel

// End to end against the real Go core (core/libwantastic.a): GoCoreEngine
// calls the C interface, the replies decode into the Swift models the app
// and the extension use. No utun is needed: a socketpair stands in for the
// extension's fd, and the hub is a local UDP port nobody listens on, so the
// core runs but never completes a handshake.

/// One account config the way the daemon stores it (config.conf), for a
/// device at `address` behind the given hub.
private func accountConfig(hubPort: Int) -> String {
    let object: [String: Any] = [
        "device_id": "apple-integration-test",
        "private_key": wireGuardKey(clamped: true),
        "server": [
            "endpoint": "127.0.0.1",
            "port": hubPort,
            "public_key": wireGuardKey(clamped: false),
            "allowed_ips": ["10.99.0.0/24"],
        ] as [String: Any],
        "interface": [
            "addresses": ["10.99.0.2/32"],
            "mtu": 1380,
            "dns": ["10.99.0.1"],
        ] as [String: Any],
        // Keeps the test off the real gateway (PCP / NAT-PMP / UPnP).
        "disable_port_mapping": true,
    ]
    let data = try! JSONSerialization.data(withJSONObject: object)
    return String(decoding: data, as: UTF8.self)
}

/// 32 random bytes in base64; a private key is clamped as curve25519 wants.
private func wireGuardKey(clamped: Bool) -> String {
    var key = [UInt8](repeating: 0, count: 32)
    for i in key.indices { key[i] = UInt8.random(in: 0...255) }
    if clamped {
        key[0] &= 248
        key[31] = key[31] & 127 | 64
    }
    return Data(key).base64EncodedString()
}

/// A loopback UDP port that was free a moment ago: the unreachable hub.
private func unusedUDPPort() throws -> Int {
    let s = socket(AF_INET, SOCK_DGRAM, 0)
    try #require(s >= 0)
    defer { close(s) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(s, sa, len) == 0 && getsockname(s, sa, &len) == 0
        }
    }
    try #require(bound)
    return Int(UInt16(bigEndian: addr.sin_port))
}

/// The two ends of the stand-in utun: the core gets `tun`, `host` plays the
/// kernel side. Both stay open until `close`.
private struct FakeTun {
    let tun: Int32
    let host: Int32

    init() throws {
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0)
        (tun, host) = (fds[0], fds[1])
    }

    var tunIsOpen: Bool { fcntl(tun, F_GETFD) != -1 }

    func close() {
        _ = Darwin.close(tun)
        _ = Darwin.close(host)
    }
}

/// A fresh state directory, standing in for the App Group container.
private func makeStateDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("wantastic-integration-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Removes the state directory. The core's WUSP goroutines may still write
/// their cache for a moment after `wt_stop`, so the removal is retried.
private func removeStateDirectory(_ dir: URL) async {
    for _ in 0..<20 {
        if (try? FileManager.default.removeItem(at: dir)) != nil { return }
        try? await Task.sleep(for: .milliseconds(250))
    }
}

/// Lines of the core's log that report a panic or a runtime crash.
private func panicLines(in dir: URL) -> [String] {
    let log = dir.appendingPathComponent("wantastic-core.log")
    guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
    return text.split(separator: "\n").map(String.init).filter {
        $0.localizedCaseInsensitiveContains("panic") || $0.contains("fatal error:")
    }
}

private func encode(_ request: ProviderRequest) throws -> String {
    String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
}

private func decode<T: Decodable>(_ type: T.Type, _ reply: String?) throws -> T {
    let reply = try #require(reply, "the core gave no reply")
    return try JSONDecoder().decode(type, from: Data(reply.utf8))
}

/// Waits until `condition` holds, up to `seconds`.
private func eventually(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

/// Records the events the core delivers.
private final class EventLog: Sendable {
    private let events = OSAllocatedUnfairLock(initialState: [CoreEvent]())
    var all: [CoreEvent] { events.withLock { $0 } }
    func record(_ event: CoreEvent) { events.withLock { $0.append(event) } }
}

/// Records what a TunnelSession hands to NetworkExtension, after mapping it
/// the way the provider does.
private final class RecordingApplier: TunnelSettingsApplier {
    private let lock = OSAllocatedUnfairLock(initialState: [NetworkSettings]())
    var applied: [NetworkSettings] { lock.withLock { $0 } }

    func apply(_ settings: NetworkSettings) async throws {
        _ = try NetworkSettingsMapper.map(settings)
        lock.withLock { $0.append(settings) }
    }
}

/// The settings the test config yields while connected (CONTRACT.md A.5).
private let connectedSettings = NetworkSettings(
    addresses: ["10.99.0.2/32"], mtu: 1380, includedRoutes: ["10.99.0.0/24"],
    excludedRoutes: ["127.0.0.1/32"], defaultRoute: false, dnsServers: ["10.99.0.1"],
    dnsMatchDomains: [], tunnelRemoteAddress: "127.0.0.1")

// The core is one per process, so the tests run one after the other.
@Suite(.serialized)
struct CoreIntegrationTests {
    let engine = GoCoreEngine.shared

    @Test func engineBeforeStart() throws {
        let settings = try NetworkSettingsMapper.decode(try #require(engine.networkSettings()))
        #expect(settings.addresses.isEmpty)
        #expect(settings.includedRoutes.isEmpty)

        let reply = try decode(ControlReply.self, engine.request(try encode(.status)))
        #expect(!reply.ok)
        #expect(reply.error.contains("not running"))

        // Bad input comes back as an error, not a crash.
        #expect(throws: CoreEngineError.self) { try engine.start(config: "[1]", tunFD: 5, stateDir: "/tmp") }
        #expect(throws: CoreEngineError.self) { try engine.start(config: "{}", tunFD: 5, stateDir: "") }
        #expect(try decode(ControlReply.self, engine.request("garbage")).ok == false)
    }

    @Test func engineEndToEnd() async throws {
        let tun = try FakeTun()
        defer { tun.close() }
        let stateDir = try makeStateDirectory()
        let config = accountConfig(hubPort: try unusedUDPPort())

        let events = EventLog()
        engine.setEventHandler { events.record($0) }
        defer { engine.setEventHandler(nil) }

        try engine.start(config: config, tunFD: tun.tun, stateDir: stateDir.path)
        #expect(throws: CoreEngineError.self) {
            try engine.start(config: config, tunFD: tun.tun, stateDir: stateDir.path)
        }

        // status: the envelope and agent.StatusResponse from one reply.
        let statusReply = try #require(engine.request(try encode(.status)))
        let envelope = try decode(ControlReply.self, statusReply)
        #expect(envelope.ok, "status: \(envelope.error)")
        let status = try decode(StatusResponse.self, statusReply)
        #expect(status.running)
        #expect(status.deviceRunning)
        #expect(status.tunMode)
        #expect(status.ips == ["10.99.0.2/32"])
        #expect(!status.pubKey.isEmpty)
        #expect(status.serverEndpoint.contains("127.0.0.1"))
        // No handshake with a hub that does not answer.
        #expect(status.hubLastHandshake == 0)

        let exit = try decode(ExitNodeResponse.self, engine.request(try encode(.exitStatus)))
        #expect(exit.ok, "exitnode.status: \(exit.error)")
        #expect(exit.state.using == nil)

        let accounts = try decode(AccountsResponse.self, engine.request(try encode(.accounts)))
        #expect(accounts.ok, "accounts: \(accounts.error)")

        let unknown = try decode(ControlReply.self, engine.request(#"{"op":"nope"}"#))
        #expect(!unknown.ok)

        // wt_network_settings decodes and maps to NetworkExtension settings.
        let settingsJSON = try #require(engine.networkSettings())
        #expect(try NetworkSettingsMapper.decode(settingsJSON) == connectedSettings)
        let mapped = try NetworkSettingsMapper.map(json: settingsJSON)
        #expect(mapped.tunnelRemoteAddress == "127.0.0.1")
        #expect(mapped.ipv4Settings?.addresses == ["10.99.0.2"])
        #expect(mapped.ipv4Settings?.excludedRoutes?.map(\.destinationAddress) == ["127.0.0.1"])
        #expect(mapped.mtu == 1380)

        // A state event arrives on a core thread through the C callback.
        // (A settings event may be dropped because the settings were already
        // read above, so only the state event is required.)
        #expect(await eventually(5) { events.all.contains(.state) }, "events: \(events.all)")

        // disconnect drops the tenant routes; connect brings them back.
        #expect(try decode(ControlReply.self, engine.request(try encode(.disconnect))).ok)
        #expect(try NetworkSettingsMapper.decode(try #require(engine.networkSettings())).includedRoutes.isEmpty)
        #expect(try decode(ControlReply.self, engine.request(try encode(.connect))).ok)
        #expect(await eventually(5) {
            (try? NetworkSettingsMapper.decode(engine.networkSettings() ?? "")) == connectedSettings
        })

        engine.stop()
        #expect(tun.tunIsOpen, "wt_stop closed the extension's fd")
        #expect(!(try decode(ControlReply.self, engine.request(try encode(.status))).ok))
        #expect(try NetworkSettingsMapper.decode(try #require(engine.networkSettings())).addresses.isEmpty)
        engine.stop() // a second stop is harmless

        // The provider may start with an empty config: the one the core
        // stored in the state directory.
        try engine.start(config: "", tunFD: tun.tun, stateDir: stateDir.path)
        let restarted = try decode(StatusResponse.self, engine.request(try encode(.status)))
        #expect(restarted.ips == ["10.99.0.2/32"])
        engine.stop()
        #expect(tun.tunIsOpen)

        // Give stray core goroutines time to fail: a Go panic would kill the
        // test process here instead of passing unnoticed.
        try await Task.sleep(for: .seconds(1))
        #expect(panicLines(in: stateDir).isEmpty, "core log: \(panicLines(in: stateDir))")
        await removeStateDirectory(stateDir)
    }

    /// The provider's own path: TunnelSession starts the real core on the fd,
    /// applies its settings, forwards app messages and stops it.
    @Test func tunnelSessionOnTheRealCore() async throws {
        let tun = try FakeTun()
        defer { tun.close() }
        let stateDir = try makeStateDirectory()
        let config = accountConfig(hubPort: try unusedUDPPort())

        let fd = tun.tun
        let session = TunnelSession(engine: engine, findTunFD: { fd })
        let applier = RecordingApplier()
        try await session.start(config: config, stateDir: stateDir.path, applier: applier)
        #expect(applier.applied.first == connectedSettings)
        #expect(await session.applied == connectedSettings)

        // An app message as TunnelController sends it, through the session.
        let reply = await session.request(try JSONEncoder().encode(ProviderRequest.status))
        #expect(try JSONDecoder().decode(ControlReply.self, from: reply).ok)
        let status = try JSONDecoder().decode(StatusResponse.self, from: reply)
        #expect(status.running)
        #expect(status.ips == ["10.99.0.2/32"])

        // A settings change in the core reaches the applier through the event.
        let before = applier.applied.count
        #expect(try JSONDecoder().decode(
            ControlReply.self, from: await session.request(try JSONEncoder().encode(ProviderRequest.disconnect))).ok)
        #expect(await eventually(5) {
            applier.applied.count > before && applier.applied.last?.includedRoutes.isEmpty == true
        }, "applied: \(applier.applied)")

        await session.stop()
        #expect(await session.applied == nil)
        #expect(tun.tunIsOpen)
        let afterStop = try JSONDecoder().decode(
            ControlReply.self, from: await session.request(try JSONEncoder().encode(ProviderRequest.status)))
        #expect(!afterStop.ok)

        try await Task.sleep(for: .seconds(1))
        #expect(panicLines(in: stateDir).isEmpty, "core log: \(panicLines(in: stateDir))")
        await removeStateDirectory(stateDir)
    }
}
