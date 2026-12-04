import Foundation
import Testing
@testable import WantasticTunnel

private let exitNodeOn = contractExample.replacingOccurrences(of: #""default_route": false"#, with: #""default_route": true"#)

/// The provider's behaviour (start, settings events, app messages, stop)
/// through `TunnelSession`, since `NEPacketTunnelProvider` cannot be created
/// outside a running extension.
@Suite struct TunnelSessionTests {
    private func makeSession(_ engine: FakeCoreEngine, fd: Int32? = 7) -> TunnelSession {
        TunnelSession(engine: engine, findTunFD: { fd })
    }

    @Test func startAppliesTheCoreSettings() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = RecordingApplier()
        let session = makeSession(engine)
        try await session.start(config: #"{"id":"acct"}"#, stateDir: "/tmp/group", applier: applier)

        let started = try #require(engine.state.withLockUnchecked { $0.started })
        #expect(started.config == #"{"id":"acct"}"#)
        #expect(started.tunFD == 7)
        #expect(started.stateDir == "/tmp/group")
        #expect(applier.applied == [try NetworkSettingsMapper.decode(contractExample)])
        #expect(await session.applied?.addresses == ["10.6.85.98/32"])
        #expect(engine.hasHandler)
    }

    @Test func settingsEventReappliesNewSettings() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = RecordingApplier()
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)

        engine.publish(settings: exitNodeOn)
        #expect(await eventually { applier.applied.count == 2 })
        #expect(applier.applied.last?.defaultRoute == true)
        #expect(await session.applied?.defaultRoute == true)
    }

    @Test func unchangedSettingsAreNotReapplied() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = RecordingApplier()
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)

        engine.publish(settings: contractExample)
        engine.publish(settings: exitNodeOn)
        #expect(await eventually { applier.applied.count == 2 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(applier.applied.map(\.defaultRoute) == [false, true])
    }

    @Test func settingsChangedDuringStartEndApplied() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        engine.state.withLockUnchecked { s in
            s.duringStart = { engine.publish(settings: exitNodeOn) }
        }
        let applier = RecordingApplier()
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)
        #expect(applier.applied.last?.defaultRoute == true)
    }

    @Test func appMessageGoesToTheCoreAndBack() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        engine.state.withLockUnchecked { s in
            s.reply = { json in json.contains(#""op":"status""#) ? #"{"ok":true,"connected":true}"# : nil }
        }
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: RecordingApplier())

        let reply = await session.request(Data(#"{"op":"status"}"#.utf8))
        #expect(String(decoding: reply, as: UTF8.self) == #"{"ok":true,"connected":true}"#)
        #expect(engine.state.withLockUnchecked { $0.requests } == [#"{"op":"status"}"#])

        // No reply from the core becomes an error reply, not empty data.
        let missing = await session.request(Data(#"{"op":"ping"}"#.utf8))
        let object = try #require(try JSONSerialization.jsonObject(with: missing) as? [String: Any])
        #expect(object["ok"] as? Bool == false)
        #expect((object["error"] as? String)?.isEmpty == false)
    }

    @Test func hostMemoryIsAnsweredByTheExtensionNotTheCore() async throws {
        let engine = FakeCoreEngine()
        let reply = await makeSession(engine).request(Data(#"{"op":"host.memory"}"#.utf8))
        let object = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
        #expect(object["ok"] as? Bool == true)
        #expect((object["phys_footprint"] as? NSNumber)?.uint64Value ?? 0 > 0)
        #expect(object["available"] != nil)
        #expect(engine.state.withLockUnchecked { $0.requests }.isEmpty)
        // An op that only mentions the name is still the core's.
        #expect(!HostMemoryProbe.matches(#"{"op":"accounts.rename","name":"host.memory"}"#))
    }

    @Test func nonUTF8MessageIsRefused() async throws {
        let engine = FakeCoreEngine()
        let reply = await makeSession(engine).request(Data([0xFF, 0xFE]))
        let object = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
        #expect(object["ok"] as? Bool == false)
        #expect(engine.state.withLockUnchecked { $0.requests }.isEmpty)
    }

    @Test func stopStopsTheCoreAndIgnoresLaterEvents() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = RecordingApplier()
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)

        await session.stop()
        #expect(engine.state.withLockUnchecked { $0.stopCount } == 1)
        #expect(!engine.hasHandler)
        #expect(await session.applied == nil)

        await session.handle(.settings)
        #expect(applier.applied.count == 1)
    }

    @Test func secondStartIsRefused() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: RecordingApplier())
        await #expect(throws: TunnelConfiguration.Failure.alreadyRunning) {
            try await session.start(config: "{}", stateDir: "/tmp", applier: RecordingApplier())
        }
        #expect(engine.hasHandler)
    }

    @Test func stopDuringStartStopsTheCoreAfterItStarted() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let release = DispatchSemaphore(value: 0)
        // Holds `wt_start` on its dispatch thread until the test lets go.
        engine.state.withLockUnchecked { $0.duringStart = { release.wait() } }
        let applier = RecordingApplier()
        let session = makeSession(engine)

        let start = Task { try await session.start(config: "{}", stateDir: "/tmp", applier: applier) }
        #expect(await eventually { engine.state.withLockUnchecked { $0.started != nil } })
        let stop = Task { await session.stop() }
        #expect(await eventually { !engine.hasHandler })
        // The stop waits for the start instead of racing `wt_start`.
        #expect(engine.state.withLockUnchecked { $0.stopCount } == 0)

        release.signal()
        await stop.value
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(engine.state.withLockUnchecked { $0.stopCount } == 1)
        #expect(applier.applied.isEmpty)
        #expect(await session.applied == nil)
        #expect(!engine.hasHandler)
    }

    @Test func stopWaitsForAnApplyInFlight() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = GatedApplier()
        let session = makeSession(engine)
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)

        applier.hold()
        engine.publish(settings: exitNodeOn)
        #expect(await eventually { applier.started.count == 2 })
        let stop = Task { await session.stop() }
        #expect(await eventually { !engine.hasHandler })
        #expect(engine.state.withLockUnchecked { $0.stopCount } == 0)

        applier.release()
        await stop.value
        #expect(engine.state.withLockUnchecked { $0.stopCount } == 1)
        // The apply that finished after stop is not recorded as applied.
        #expect(await session.applied == nil)
    }

    @Test func startFailureFromTheCoreIsReported() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        engine.state.withLockUnchecked { $0.startError = .startFailed("bad config") }
        let applier = RecordingApplier()
        await #expect(throws: CoreEngineError.startFailed("bad config")) {
            try await makeSession(engine).start(config: "{}", stateDir: "/tmp", applier: applier)
        }
        #expect(applier.applied.isEmpty)
        #expect(!engine.hasHandler)
    }

    @Test func unusableSettingsStopTheCore() async throws {
        let engine = FakeCoreEngine(settings: #"{"addresses":["10.0.0.2/32"],"excluded_routes":["nope"]}"#)
        await #expect(throws: NetworkSettingsError.invalidCIDR("nope")) {
            try await makeSession(engine).start(config: "{}", stateDir: "/tmp", applier: RecordingApplier())
        }
        #expect(engine.state.withLockUnchecked { $0.stopCount } == 1)
    }

    @Test func placeholderSettingsBringUpTheUtun() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let applier = RecordingApplier()
        // The fd appears only once something was applied.
        let session = TunnelSession(engine: engine, findTunFD: { applier.applied.isEmpty ? nil : 9 })
        try await session.start(config: "{}", stateDir: "/tmp", applier: applier)
        #expect(engine.state.withLockUnchecked { $0.started?.tunFD } == 9)
        #expect(applier.applied.count == 2)
        #expect(applier.applied.first == NetworkSettings())
    }

    @Test func noUtunFails() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        await #expect(throws: TunnelConfiguration.Failure.noTunnelFD) {
            try await makeSession(engine, fd: nil).start(config: "{}", stateDir: "/tmp", applier: RecordingApplier())
        }
        #expect(engine.state.withLockUnchecked { $0.started } == nil)
    }

    @Test func pathChangesReachTheCoreAsNetworkChanged() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let source = FakePathSource()
        let session = TunnelSession(engine: engine, findTunFD: { 7 }, pathSource: source, pathDebounce: .milliseconds(20))
        try await session.start(config: "{}", stateDir: "/tmp", applier: RecordingApplier())
        #expect(await eventually { source.isStarted })

        let changed: @Sendable () -> Int = {
            engine.state.withLockUnchecked { $0.requests.filter { $0.contains(#""op":"network.changed""#) }.count }
        }
        source.push(NetworkPathSnapshot(satisfied: true, interfaces: ["en0:wifi"]))
        source.push(NetworkPathSnapshot(satisfied: true, interfaces: ["en7:wiredEthernet"]))
        source.push(NetworkPathSnapshot(satisfied: true, interfaces: ["en7:wiredEthernet", "en0:wifi"]))
        #expect(await eventually { changed() == 1 })
        // The reason says what moved.
        let sent = engine.state.withLockUnchecked { $0.requests.last { $0.contains("network.changed") } } ?? ""
        let object = try #require(try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: String])
        #expect(object["reason"] == "interfaces en0:wifi -> en7:wiredEthernet,en0:wifi")

        await session.stop()
        #expect(source.isCancelled)
        source.push(NetworkPathSnapshot(satisfied: true, interfaces: ["pdp_ip0:cellular"]))
        try await Task.sleep(for: .milliseconds(100))
        #expect(changed() == 1)
    }

    /// A session started again after stop watches the path again.
    @Test func pathChangesReachTheCoreAfterARestart() async throws {
        let engine = FakeCoreEngine(settings: contractExample)
        let source = FakePathSource()
        let session = TunnelSession(engine: engine, findTunFD: { 7 }, pathSource: source, pathDebounce: .milliseconds(20))
        try await session.start(config: "{}", stateDir: "/tmp", applier: RecordingApplier())
        #expect(await eventually { source.isStarted })
        await session.stop()
        #expect(source.isCancelled)

        try await session.start(config: "{}", stateDir: "/tmp", applier: RecordingApplier())
        #expect(await eventually { source.isStarted && source.starts == 2 })
        let changed: @Sendable () -> Int = {
            engine.state.withLockUnchecked { $0.requests.filter { $0.contains(#""op":"network.changed""#) }.count }
        }
        source.push(NetworkPathSnapshot(satisfied: true, interfaces: ["en0:wifi"]))
        source.push(NetworkPathSnapshot(satisfied: true, interfaces: ["en7:wiredEthernet"]))
        #expect(await eventually { changed() == 1 })
        await session.stop()
    }
}
