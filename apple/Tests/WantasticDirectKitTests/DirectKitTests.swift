import Foundation
import Testing
@testable import WantasticDirectKit

@Suite struct DirectFlavourTests {
    @Test func identifiers() {
        #expect(DirectFlavour.isDirect(bundleID: "app.wantastic.mac.direct"))
        #expect(DirectFlavour.isDirect(bundleID: "app.wantastic.mac.direct.tunnel"))
        #expect(!DirectFlavour.isDirect(bundleID: "app.wantastic.mac"))
        #expect(!DirectFlavour.isDirect(bundleID: "app.wantastic.mac.directory"))
        #expect(!DirectFlavour.isDirect(bundleID: nil))
        // The Mach service is an immediate child of the team-prefixed group.
        #expect(DirectFlavour.machServiceName.hasPrefix(DirectFlavour.appGroup + "."))
        #expect(!DirectFlavour.machServiceName.dropFirst(DirectFlavour.appGroup.count + 1).contains("."))
        #expect(DirectFlavour.appGroup.hasPrefix(DirectFlavour.teamID + "."))
    }
}

@Suite struct MigrationStateFileTests {
    @Test func readsTheDaemonsFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wt-state-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        // As wantasticd writes it (compact, state first).
        try Data(#"{"state":"waiting_user","since":"2026-12-04T10:00:00Z","app_version":"1.0.105","last_error":"x","prompts":1}"#.utf8).write(to: url)
        let s = try #require(DaemonMigrationState.read(url))
        #expect(s.state == .waitingUser && s.appVersion == "1.0.105" && s.lastError == "x")
        #expect(s.needsMigrationWindow && s.daemonOwnsTunnel)

        try Data(#"{"state":"done"}"#.utf8).write(to: url)
        let done = try #require(DaemonMigrationState.read(url))
        #expect(!done.needsMigrationWindow && !done.daemonOwnsTunnel)

        try Data(#"{"state":"some_future_state"}"#.utf8).write(to: url)
        #expect(DaemonMigrationState.read(url)?.state == .unknown)
        #expect(DaemonMigrationState.read(url.appendingPathExtension("missing")) == nil)
    }
}

@Suite struct ExtensionReplacementTests {
    @Test func replacesOnAnyDifference() {
        #expect(ExtensionReplacement.decide(installedShort: "1.0.104", installedBuild: "100010499",
                                            bundledShort: "1.0.105", bundledBuild: "100010599") == .replace)
        // A rollback build replaces too.
        #expect(ExtensionReplacement.decide(installedShort: "1.0.105", installedBuild: "100010599",
                                            bundledShort: "1.0.104", bundledBuild: "100010499") == .replace)
        #expect(ExtensionReplacement.decide(installedShort: "1.0.105", installedBuild: "100010599",
                                            bundledShort: "1.0.105", bundledBuild: "100010503") == .replace)
        #expect(ExtensionReplacement.decide(installedShort: "1.0.105", installedBuild: "100010599",
                                            bundledShort: "1.0.105", bundledBuild: "100010599") == .cancel)
    }
}

@Suite struct UpdatePolicyTests {
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    func at(_ hour: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: hour))!
    }

    @Test func quietMoments() {
        let p = UpdateInstallPolicy()
        let busy = at(14).addingTimeInterval(-60)
        #expect(!p.installNow(now: at(14), downloadedAt: at(13), lastTraffic: busy, critical: false, calendar: calendar))
        #expect(p.installNow(now: at(14), downloadedAt: at(13), lastTraffic: busy, critical: true, calendar: calendar))
        #expect(p.installNow(now: at(14), downloadedAt: at(13), lastTraffic: at(14).addingTimeInterval(-601), critical: false, calendar: calendar))
        #expect(p.installNow(now: at(3), downloadedAt: at(2), lastTraffic: at(3), critical: false, calendar: calendar))
        #expect(!p.installNow(now: at(5), downloadedAt: at(4), lastTraffic: at(5), critical: false, calendar: calendar))
        // At the latest 24 h after the download.
        #expect(p.installNow(now: at(14), downloadedAt: at(14).addingTimeInterval(-86400), lastTraffic: at(14), critical: false, calendar: calendar))
    }

    @Test func channels() throws {
        let defaults = try #require(UserDefaults(suiteName: "wt-test-\(UUID().uuidString)"))
        #expect(UpdateChannels.allowed(defaults).isEmpty)
        defaults.set("beta", forKey: UpdateChannels.defaultsKey)
        #expect(UpdateChannels.allowed(defaults) == ["beta"])
    }
}

@Suite struct XPCRequestPolicyTests {
    let dir = "/Library/Application Support/Wantastic"

    func object(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }

    @Test func forcesTheExtensionsStateDirectory() {
        guard case .forward(let json) = XPCRequestPolicy.decide(#"{"op":"claim.wait","server":"s","public_key":"k","state_dir":"/Users/x/evil"}"#, stateDir: dir) else {
            Issue.record("claim.wait not forwarded"); return
        }
        #expect(object(json)["state_dir"] as? String == dir)
        #expect(object(json)["public_key"] as? String == "k")
    }

    @Test func allowlist() {
        if case .forward = XPCRequestPolicy.decide(#"{"op":"status"}"#, stateDir: dir) {} else { Issue.record("status") }
        if case .refuse = XPCRequestPolicy.decide(#"{"op":"accounts.remove","id":"a"}"#, stateDir: dir) {} else { Issue.record("accounts.remove allowed") }
        if case .refuse = XPCRequestPolicy.decide(#"{"op":"disconnect"}"#, stateDir: dir) {} else { Issue.record("disconnect allowed") }
        if case .refuse = XPCRequestPolicy.decide("not json", stateDir: dir) {} else { Issue.record("garbage allowed") }
        if case .hasConfig(let j) = XPCRequestPolicy.decide(#"{"op":"has_config"}"#, stateDir: dir) {
            #expect(object(j)["op"] as? String == "state.check" && object(j)["state_dir"] as? String == dir)
        } else { Issue.record("has_config") }
    }

    @Test func migrateState() {
        if case .migrateState = XPCRequestPolicy.decide(#"{"op":"migrate.state"}"#, stateDir: dir) {} else { Issue.record("migrate.state") }
        let reply = XPCRequestPolicy.migrateStateReply(Data(#"{"state":"done","since":"x","last_error":"e","always_on":true}"#.utf8), daemonInstalled: false)
        #expect(XPCRequestPolicy.parseMigrateState(reply)?.state == .done)
        #expect(XPCRequestPolicy.parseMigrateState(reply)?.alwaysOn == true)
        #expect(XPCRequestPolicy.parseMigrateState(reply)?.daemonInstalled == false)
        let none = XPCRequestPolicy.parseMigrateState(XPCRequestPolicy.migrateStateReply(nil, daemonInstalled: true))
        #expect(none?.state == .idle && none?.daemonInstalled == true)
        #expect(XPCRequestPolicy.parseMigrateState(XPCRequestPolicy.migrateStateReply(Data("{".utf8), daemonInstalled: true)) == nil)
        #expect(XPCRequestPolicy.parseMigrateState(nil) == nil)
    }

    @Test func migrateCheckNeedsSignedInStateAndToken() {
        let token = String(repeating: "a", count: 64)
        let ok = #"{"ok":true,"signed_in":true,"public_key":"PK"}"#
        #expect(object(XPCRequestPolicy.migrateCheckReply(ok, token: token))["token"] as? String == token)
        #expect(object(XPCRequestPolicy.migrateCheckReply(#"{"ok":true,"signed_in":false}"#, token: token))["ok"] as? Bool == false)
        #expect(object(XPCRequestPolicy.migrateCheckReply(#"{"ok":false,"error":"config.conf: bad"}"#, token: token))["error"] as? String == "config.conf: bad")
        #expect(object(XPCRequestPolicy.migrateCheckReply(ok, token: nil))["ok"] as? Bool == false)
        #expect(object(XPCRequestPolicy.migrateCheckReply(ok, token: "short"))["ok"] as? Bool == false)
        #expect(object(XPCRequestPolicy.hasConfigReply(ok))["signed_in"] as? Bool == true)
        #expect(object(XPCRequestPolicy.hasConfigReply(nil))["ok"] as? Bool == false)
    }
}

/// Records the call order; fails at a chosen step.
final class FakeSteps: MigrationSteps, @unchecked Sendable {
    let lock = NSLock()
    var calls: [String] = []
    var activation: ActivationResult = .activated
    var failAt: String?

    struct Boom: Error {}

    func record(_ s: String) throws {
        lock.lock(); calls.append(s); lock.unlock()
        if s == failAt { throw Boom() }
    }

    func activateExtension() async throws -> ActivationResult { try record("activate"); return activation }
    func checkState() async throws -> String { try record("check"); return String(repeating: "t", count: 64) }
    func saveVPNConfiguration() async throws { try record("vpn") }
    func daemon(_ op: DaemonOp, token: String) async throws { try record(op.rawValue) }
    func startTunnel() async throws { try record("start") }
    func waitConnected() async throws { try record("connected") }
    func stopTunnel() async { try? record("stop") }
}

@Suite struct MigrationFlowTests {
    @Test func happyPathOrder() async {
        let f = FakeSteps()
        #expect(await MigrationFlow(steps: f).run() == .committed)
        #expect(f.calls == ["activate", "check", "vpn", "ready", "release", "start", "connected", "commit"])
    }

    @Test func approvalPendingStopsBeforeTouchingTheDaemon() async {
        let f = FakeSteps()
        f.activation = .needsApproval
        #expect(await MigrationFlow(steps: f).run() == .needsApproval)
        #expect(f.calls == ["activate"])
        f.calls = []
        f.activation = .willCompleteAfterReboot
        #expect(await MigrationFlow(steps: f).run() == .rebootRequired)
    }

    @Test func failureBeforeReleaseNeverStartsTheTunnel() async {
        for step in ["check", "vpn", "ready", "release"] {
            let f = FakeSteps()
            f.failAt = step
            guard case .failed = await MigrationFlow(steps: f).run() else { Issue.record("\(step)"); continue }
            #expect(!f.calls.contains("start"), "\(step): \(f.calls)")
            #expect(!f.calls.contains("abort"), "\(step): \(f.calls)")
        }
    }

    @Test func failureAfterReleaseStopsAndAborts() async {
        for step in ["start", "connected", "commit"] {
            let f = FakeSteps()
            f.failAt = step
            guard case .failed = await MigrationFlow(steps: f).run() else { Issue.record("\(step)"); continue }
            #expect(Array(f.calls.suffix(2)) == ["stop", "abort"], "\(step): \(f.calls)")
        }
    }
}

struct RecordingPoster: HTTPPoster {
    let code: Int
    let body: String
    let seen: @Sendable (URL, [String: String]) -> Void
    func send(_ url: URL, method: String, headers: [String: String]) async throws -> (Int, Data) {
        seen(url, headers)
        return (code, Data(body.utf8))
    }
}

@Suite struct DaemonClientTests {
    @Test func postsWithTheToken() async throws {
        let box = NSLock()
        nonisolated(unsafe) var got: (URL, [String: String])?
        let c = DaemonClient(poster: RecordingPoster(code: 200, body: "{}", seen: { u, h in box.lock(); got = (u, h); box.unlock() }),
                             port: { "9555" })
        try await c.call(.release, token: "tok")
        #expect(got?.0.absoluteString == "http://127.0.0.1:9555/api/migration/release")
        #expect(got?.1 == [DaemonClient.tokenHeader: "tok"])
    }

    @Test func surfacesTheDaemonsError() async {
        let c = DaemonClient(poster: RecordingPoster(code: 429, body: #"{"error":"one release per 10 minutes"}"#, seen: { _, _ in }),
                             port: { "9034" })
        await #expect(throws: DaemonClientError.status(429, "one release per 10 minutes")) {
            try await c.call(.release, token: "t")
        }
    }

    @Test func migrationStateFromStatus() async {
        let withState = DaemonClient(poster: RecordingPoster(code: 200, body: #"{"running":true,"migration":{"state":"waiting_user","last_error":"x"}}"#, seen: { _, _ in }), port: { "9034" })
        let s = await withState.migrationState()
        #expect(s?.state == .waitingUser && s?.lastError == "x")
        let none = DaemonClient(poster: RecordingPoster(code: 200, body: #"{"running":true}"#, seen: { _, _ in }), port: { "9034" })
        #expect(await none.migrationState()?.state == .idle)
        let down = DaemonClient(poster: RecordingPoster(code: 500, body: "", seen: { _, _ in }), port: { "9034" })
        #expect(await down.migrationState() == nil)
    }

    @Test func portFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wt-port-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(DaemonClient.readPort(url) == "9034")
        try Data("9040\n".utf8).write(to: url)
        #expect(DaemonClient.readPort(url) == "9040")
    }
}
