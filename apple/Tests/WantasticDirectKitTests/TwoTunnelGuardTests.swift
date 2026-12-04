import Foundation
import Testing
@testable import WantasticDirectKit

@Suite struct ExtensionStartGuardTests {
    typealias G = ExtensionStartGuard

    func st(_ p: DaemonMigrationState.Phase, rollingBack: Bool? = nil) -> G.StateFile {
        .state(DaemonMigrationState(state: p, rollingBack: rollingBack))
    }

    /// Every state × daemon presence: the native tunnel starts only when the
    /// daemon handed the device over or is not installed; unknown counts as
    /// installed (fail closed).
    @Test func table() {
        let handedOver: [G.StateFile] = [st(.committed), st(.done), st(.released), st(.released, rollingBack: false)]
        let daemonOwns: [G.StateFile] = [
            .absent, .unreadable, st(.idle), st(.downloading), st(.installed), st(.waitingUser), st(.ready),
            st(.released, rollingBack: true), st(.deferred), st(.blockedForeignApp), st(.blockedNoGUIUser),
            st(.blockedOldMacOS), st(.unknown),
        ]
        for state in handedOver {
            for daemon in [G.DaemonPresence.absent, .present, .unknown] {
                #expect(G.refusal(daemon: daemon, state: state) == nil, "\(state) \(daemon)")
            }
        }
        for state in daemonOwns {
            #expect(G.refusal(daemon: .absent, state: state) == nil, "no daemon, \(state)")
            #expect(G.refusal(daemon: .present, state: state) != nil, "daemon, \(state)")
            #expect(G.refusal(daemon: .unknown, state: state) != nil, "unknown daemon, \(state)")
        }
    }

    @Test func liveChecksOnFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wt-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plist = dir.appendingPathComponent("com.wantastic.wantasticd.plist")
        let state = dir.appendingPathComponent("state.json")

        // A Mac that never had the daemon.
        #expect(G.check(plist: plist, stateFile: state) == nil)
        // A daemon Mac with the rollout off: no state file at all.
        try Data("x".utf8).write(to: plist)
        #expect(G.check(plist: plist, stateFile: state) != nil)
        // Corrupt state: closed.
        try Data("{".utf8).write(to: state)
        #expect(G.readState(at: state) == .unreadable)
        #expect(G.check(plist: plist, stateFile: state) != nil)
        // Handed over.
        try Data(#"{"state":"released","since":"x"}"#.utf8).write(to: state)
        #expect(G.check(plist: plist, stateFile: state) == nil)
        try Data(#"{"state":"released","rolling_back":true}"#.utf8).write(to: state)
        #expect(G.check(plist: plist, stateFile: state) != nil)
        try Data(#"{"state":"done"}"#.utf8).write(to: state)
        #expect(G.check(plist: plist, stateFile: state) == nil)
        // A path that cannot be checked is unknown, never absent.
        try Data("f".utf8).write(to: dir.appendingPathComponent("file"))
        let blocked = dir.appendingPathComponent("file/inside-a-file") // ENOTDIR
        #expect(G.daemonPresence(at: blocked) == .unknown)
    }
}

@Suite struct OnDemandPolicyTests {
    @Test func enabledOnceAfterTheMoveWhenTheDaemonWasAlwaysOn() {
        let done = DaemonMigrationState(state: .done, alwaysOn: true)
        #expect(OnDemandPolicy.shouldEnable(done, alreadyApplied: false))
        #expect(OnDemandPolicy.shouldEnable(DaemonMigrationState(state: .committed, alwaysOn: true), alreadyApplied: false))
        #expect(!OnDemandPolicy.shouldEnable(done, alreadyApplied: true))
        #expect(!OnDemandPolicy.shouldEnable(DaemonMigrationState(state: .done), alreadyApplied: false))
        #expect(!OnDemandPolicy.shouldEnable(DaemonMigrationState(state: .done, alwaysOn: false), alreadyApplied: false))
        #expect(!OnDemandPolicy.shouldEnable(DaemonMigrationState(state: .released, alwaysOn: true), alreadyApplied: false))
        #expect(!OnDemandPolicy.shouldEnable(nil, alreadyApplied: false))
    }

    @Test func stateFileCarriesAlwaysOn() throws {
        let s = try JSONDecoder().decode(DaemonMigrationState.self, from: Data(#"{"state":"done","always_on":true,"rolling_back":false}"#.utf8))
        #expect(s.alwaysOn == true && s.rollingBack == false)
    }
}

@Suite struct TunnelActivityTests {
    let t = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func drivesTheQuietTimePolicy() {
        var a = TunnelActivity()
        let policy = UpdateInstallPolicy()
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let noon = utc.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 12))!
        // Unknown status is busy: no install in the middle of the day.
        #expect(a.lastTraffic(now: noon) == noon)
        #expect(!policy.installNow(now: noon, downloadedAt: noon, lastTraffic: a.lastTraffic(now: noon), critical: false, calendar: utc))
        // Connected: busy.
        a.update(connected: true, at: noon)
        #expect(!policy.installNow(now: noon + 3600, downloadedAt: noon, lastTraffic: a.lastTraffic(now: noon + 3600), critical: false, calendar: utc))
        // Down for 10 minutes: quiet.
        a.update(connected: false, at: noon + 3600)
        #expect(a.lastTraffic(now: noon + 3700) == noon + 3600)
        #expect(!policy.installNow(now: noon + 3600 + 300, downloadedAt: noon, lastTraffic: a.lastTraffic(now: noon + 3900), critical: false, calendar: utc))
        #expect(policy.installNow(now: noon + 3600 + 601, downloadedAt: noon, lastTraffic: a.lastTraffic(now: noon + 4201), critical: false, calendar: utc))
        // Never connected and known down: nothing to interrupt.
        var b = TunnelActivity()
        b.update(connected: false, at: noon)
        #expect(b.lastTraffic(now: noon) == nil)
    }
}
