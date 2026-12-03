import Foundation
import NetworkExtension
import os
import Testing
@testable import WantasticTunnel

/// Settings that differ from `contractExample` only in the MTU, so each
/// apply can be told apart.
private func withMTU(_ mtu: Int) -> String {
    contractExample.replacingOccurrences(of: #""mtu": 1420"#, with: #""mtu": \#(mtu)"#)
}

/// Fails the applies whose index (0 based) is in `failing`, records the rest.
private final class FailingApplier: TunnelSettingsApplier {
    struct Refused: Error {}
    private let lock = OSAllocatedUnfairLock(initialState: (calls: 0, applied: [NetworkSettings]()))
    private let failing: Set<Int>

    init(failing: Set<Int>) { self.failing = failing }

    var applied: [NetworkSettings] { lock.withLock { $0.applied } }
    var calls: Int { lock.withLock { $0.calls } }

    func apply(_ settings: NetworkSettings) async throws {
        _ = try NetworkSettingsMapper.map(settings)
        let fail = lock.withLock { s in
            defer { s.calls += 1 }
            if failing.contains(s.calls) { return true }
            s.applied.append(settings)
            return false
        }
        if fail { throw Refused() }
    }
}

/// CONTRACT.md B requirements the other suites leave out: which events
/// re-apply, coalescing, re-apply failures, missing settings and requests
/// that run side by side.
@Suite struct TunnelSessionContractTests {
    private func makeSession(_ engine: FakeCoreEngine) -> TunnelSession {
        TunnelSession(engine: engine, findTunFD: { 7 })
    }

    /// Only `settings` events re-read the core; `state` is for the app.
    @Test func stateEventDoesNotReapply() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = RecordingApplier()
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)

        engine.state.withLockUnchecked { $0.settingsJSON = withMTU(1280) }
        await session.handle(.state)
        #expect(applier.applied.count == 1)
        #expect(await session.applied?.mtu == 1420)

        await session.handle(.settings)
        #expect(applier.applied.map(\.mtu) == [1420, 1280])
    }

    /// Events that arrive while an apply is in flight are folded into one
    /// more apply of the core's latest settings.
    @Test func eventsDuringAnApplyAreCoalesced() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = GatedApplier()
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)

        applier.hold()
        engine.publish(settings: withMTU(1400))
        #expect(await eventually { applier.started.count == 2 })
        engine.publish(settings: withMTU(1380))
        engine.publish(settings: withMTU(1360))
        // Let both events reach the session while the apply is held.
        try await Task.sleep(for: .milliseconds(50))
        applier.release()

        #expect(await eventually { await session.applied?.mtu == 1360 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(applier.started.map(\.mtu) == [1420, 1400, 1360])
    }

    /// A failed re-apply is logged, not fatal: the core keeps running and
    /// the next settings event applies again.
    @Test func failedReapplyKeepsTheTunnelUp() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = FailingApplier(failing: [1])
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)

        engine.publish(settings: withMTU(1400))
        #expect(await eventually { applier.calls == 2 })
        #expect(engine.state.withLockUnchecked { $0.stopCount } == 0)
        #expect(engine.hasHandler)
        #expect(await session.applied?.mtu == 1420)

        engine.publish(settings: withMTU(1380))
        #expect(await eventually { await session.applied?.mtu == 1380 })
        #expect(applier.applied.map(\.mtu) == [1420, 1380])
    }

    /// A core that starts but reports no settings is stopped again.
    @Test func noSettingsFromTheCoreStopsIt() async throws {
        let engine = FakeCoreEngine(settings: nil)
        let applier = RecordingApplier()
        await #expect(throws: NetworkSettingsError.self) {
            try await makeSession(engine).start(config: "{}", stateDir: "/tmp", applier: applier)
        }
        #expect(engine.state.withLockUnchecked { $0.stopCount } == 1)
        #expect(!engine.hasHandler)
        #expect(applier.applied.isEmpty)
    }

    /// A first apply the system refuses fails the start and stops the core.
    @Test func refusedFirstApplyStopsTheCore() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        await #expect(throws: FailingApplier.Refused.self) {
            try await makeSession(engine).start(config: "{}", stateDir: "/tmp", applier: FailingApplier(failing: [0]))
        }
        #expect(engine.state.withLockUnchecked { $0.stopCount } == 1)
    }

    /// A slow request (a `ping` waiting for replies) does not hold up a
    /// `status` poll sent after it.
    @Test func slowRequestDoesNotBlockOthers() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let release = DispatchSemaphore(value: 0)
        engine.state.withLockUnchecked { s in
            s.reply = { json in
                if json.contains("ping") { release.wait() }
                return #"{"ok":true}"#
            }
        }
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: RecordingApplier())

        let ping = Task { await session.request(Data(#"{"op":"ping","count":3}"#.utf8)) }
        #expect(await eventually { engine.state.withLockUnchecked { $0.requests.count } == 1 })
        let status = await session.request(Data(#"{"op":"status"}"#.utf8))
        #expect(String(decoding: status, as: UTF8.self) == #"{"ok":true}"#)

        release.signal()
        #expect(String(decoding: await ping.value, as: UTF8.self) == #"{"ok":true}"#)
    }

    /// The app may poll `status` before the tunnel is up; the request still
    /// reaches the core rather than being refused by the session.
    @Test func requestBeforeStartReachesTheCore() async throws {
        let engine = FakeCoreEngine()
        let reply = await makeSession(engine).request(Data(#"{"op":"status"}"#.utf8))
        #expect(String(decoding: reply, as: UTF8.self) == #"{"ok":true}"#)
        #expect(engine.state.withLockUnchecked { $0.requests } == [#"{"op":"status"}"#])
    }

    /// After a stop the session can be started again (reconnect).
    @Test func restartAfterStop() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = RecordingApplier()
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)
        await session.stop()
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)
        #expect(engine.hasHandler)
        #expect(applier.applied.count == 2)
        #expect(await session.applied == (try NetworkSettingsMapper.decode(contractExample)))
    }
}

private func v4Routes(_ routes: [NEIPv4Route]?) -> [String] {
    (routes ?? []).map { "\($0.destinationAddress)/\($0.destinationSubnetMask)" }
}

private func v6Routes(_ routes: [NEIPv6Route]?) -> [String] {
    (routes ?? []).map { "\($0.destinationAddress)/\($0.destinationNetworkPrefixLength)" }
}

@Suite struct NetworkSettingsMapperContractTests {
    /// Blank match domains are dropped; only blanks never becomes the
    /// [""] catch-all that would send every lookup to the hub.
    @Test func blankMatchDomainsAreDropped() throws {
        var s = try NetworkSettingsMapper.decode(contractExample)
        s.dnsMatchDomains = ["", "corp.example"]
        #expect(try NetworkSettingsMapper.map(s).dnsSettings?.matchDomains == ["corp.example"])
        s.dnsMatchDomains = [""]
        #expect(try NetworkSettingsMapper.map(s).dnsSettings?.matchDomains == nil)
    }

    /// With the default route off, an IPv6 address gets its routes and no
    /// `::/0`.
    @Test func ipv6WithoutDefaultRoute() throws {
        let ne = try NetworkSettingsMapper.map(NetworkSettings(
            addresses: ["10.0.0.2/32", "fd7a:115c:a1e0::5/128"],
            includedRoutes: ["fd7a:115c:a1e0::/48"]))
        #expect(v6Routes(ne.ipv6Settings?.includedRoutes) == ["fd7a:115c:a1e0::/48"])
        #expect(ne.ipv6Settings?.excludedRoutes?.isEmpty != false)
    }

    /// The mapper adds no routes of its own: the LAN and gateway stay off
    /// the tunnel (PCP/NAT-PMP/UPnP must reach them) unless the core names
    /// them, and the hub exclusion survives the exit-node default route.
    @Test func onlyTheCoresRoutesWithExitNode() throws {
        var s = try NetworkSettingsMapper.decode(contractExample)
        s.defaultRoute = true
        s.excludedRoutes = ["172.239.44.171/32", "172.239.44.172/32"]
        let v4 = try #require(try NetworkSettingsMapper.map(s).ipv4Settings)
        #expect(v4Routes(v4.includedRoutes) == ["10.6.85.96/255.255.255.224", "0.0.0.0/0.0.0.0"])
        #expect(v4Routes(v4.excludedRoutes) == ["172.239.44.171/255.255.255.255", "172.239.44.172/255.255.255.255"])
    }

    /// An empty settings object (the placeholder the session applies to get
    /// the utun) maps without addresses, routes or DNS.
    @Test func placeholderSettingsMapToBareTunnel() throws {
        let ne = try NetworkSettingsMapper.map(NetworkSettings())
        #expect(ne.tunnelRemoteAddress == "127.0.0.1")
        #expect(ne.ipv4Settings == nil)
        #expect(ne.ipv6Settings == nil)
        #expect(ne.dnsSettings == nil)
        #expect(ne.mtu == nil)
    }

    /// Snake-case keys round-trip, so the extension and the core agree on
    /// the A.5 schema in both directions.
    @Test func encodesSnakeCase() throws {
        let s = try NetworkSettingsMapper.decode(contractExample)
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        #expect(Set(object.keys) == [
            "addresses", "mtu", "included_routes", "excluded_routes", "default_route",
            "dns_servers", "dns_match_domains", "tunnel_remote_address",
        ])
        #expect(try NetworkSettingsMapper.decode(String(decoding: JSONEncoder().encode(s), as: UTF8.self)) == s)
    }
}
