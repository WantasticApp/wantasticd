import Foundation
import Testing
@testable import WantasticControl

// TunnelController against a fake tunnel and fake provider messaging: the
// fake answers each op with canned JSON shaped like the core's replies.

@MainActor
final class FakeMessaging: ProviderMessaging {
    /// Every request sent, decoded.
    var requests: [ProviderRequest] = []
    /// The reply per op; ops without one answer {"ok": true}.
    var replies: [ProviderOp: String] = [:]

    func send(_ message: Data, timeout: Duration) async throws -> Data {
        let request = try JSONDecoder().decode(ProviderRequest.self, from: message)
        requests.append(request)
        return Data((replies[request.op] ?? #"{"ok":true}"#).utf8)
    }

    var ops: [ProviderOp] { requests.map(\.op) }
}

@MainActor
final class FakeTunnel: TunnelManaging {
    var status: TunnelStatus
    var onStatusChange: (@MainActor (TunnelStatus) -> Void)?
    let fake = FakeMessaging()
    var messaging: any ProviderMessaging { fake }
    var starts = 0
    var stops = 0
    /// The status each start found.
    var startedFrom: [TunnelStatus] = []
    /// What start does to the status: the first state at once, then one
    /// more per `advance()` (the controller's wait sleeps advance it).
    var startSequence: [TunnelStatus] = [.connected]
    /// What stop does, the same way.
    var stopSequence: [TunnelStatus] = [.disconnected]
    /// Thrown by the next start, once.
    var startError: Error?
    private var pending: [TunnelStatus] = []

    init(_ status: TunnelStatus = .disconnected) {
        self.status = status
    }

    /// The config option of each start.
    var startConfigs: [String?] = []

    func start(config: String?) async throws {
        starts += 1
        startConfigs.append(config)
        startedFrom.append(status)
        if let e = startError {
            startError = nil
            throw e
        }
        run(startSequence)
    }

    func stop() {
        stops += 1
        run(stopSequence)
    }

    private func run(_ sequence: [TunnelStatus]) {
        pending = Array(sequence.dropFirst())
        if let first = sequence.first { set(first) }
    }

    /// Moves to the next scripted state, if any.
    func advance() {
        guard !pending.isEmpty else { return }
        set(pending.removeFirst())
    }

    func set(_ s: TunnelStatus) {
        status = s
        onStatusChange?(s)
    }
}

/// A sleep the test releases by hand; it records each requested period.
@MainActor
final class StepClock {
    var requested: [Duration] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func sleep(_ d: Duration) async {
        requested.append(d)
        await withCheckedContinuation { waiters.append($0) }
    }

    func tick() {
        let w = waiters
        waiters = []
        w.forEach { $0.resume() }
    }
}

/// Lets the main actor's other tasks run until cond holds.
@MainActor
func settle(_ cond: () -> Bool) async {
    for _ in 0..<2000 where !cond() {
        await Task.yield()
    }
}

private let connectedStatus = #"""
{"ok":true,"running":true,"device_running":true,"local_access":false,"ips":["10.6.85.98/32"],
 "pubkey":"abc","rx_bytes":10,"tx_bytes":20,"peers":null,"auto_update":false,"tun_mode":true,"tun_name":"utun5",
 "exit_node":false,"exit_node_state":{"supported":true,"offering":false,"client_supported":true,
 "candidates":[{"ip":"10.6.85.99","hostname":"mini","public_key":"k","path":"direct","offers":"yes","online":true}]},
 "hub_reachable":true,"hub_last_handshake":1000,"hub_handshake_age_sec":3}
"""#

@MainActor
private func makeController(_ tunnel: FakeTunnel, clock: StepClock? = nil) -> TunnelController {
    if let clock {
        return TunnelController(loader: { _ in tunnel }, sleep: { d in await clock.sleep(d) })
    }
    // Each wait step moves the fake tunnel on by one scripted state, at no
    // real cost.
    return TunnelController(loader: { _ in tunnel }, sleep: { _ in
        await MainActor.run { tunnel.advance() }
        await Task.yield()
    })
}

@Test func modelsDecodeGoReplies() throws {
    let st = try JSONDecoder().decode(StatusResponse.self, from: Data(connectedStatus.utf8))
    #expect(st.running && st.deviceRunning && st.peers.isEmpty && st.pubKey == "abc")
    #expect(st.exitNodeState?.candidates.first?.hostname == "mini" && st.hubReachable == true)
    // Fields Go leaves out (omitempty) or writes as null fall back to zero.
    let bare = try JSONDecoder().decode(StatusResponse.self, from: Data(#"{"ips":null,"running":true}"#.utf8))
    #expect(bare.ips.isEmpty && bare.hubReachable == nil && bare.exitNodeState == nil && bare.claim == nil)
    let ping = try JSONDecoder().decode(PingResponse.self, from: Data(#"""
        {"ok":true,"count":1,"results":[{"target":"","ip":"10.0.0.2","path":"direct","sent":1,"received":1,
        "loss_pct":0,"min_ms":1.5,"avg_ms":1.5,"max_ms":1.5,"jitter_ms":0}]}
        """#.utf8))
    #expect(ping.results.first?.avgMs == 1.5)
    let acc = try JSONDecoder().decode(AccountsResponse.self, from: Data(#"""
        {"ok":true,"accounts":[{"id":"a","name":"Home","active":true}],"added":{"id":"b","name":"New","active":false,
        "pending":true,"claim_url":"https://wantastic.app/claim?key=b"}}
        """#.utf8))
    #expect(acc.accounts.count == 1 && acc.added?.claimURL == "https://wantastic.app/claim?key=b")
}

@Test func requestsEncodeSnakeCase() throws {
    let body = try JSONEncoder().encode(ProviderRequest.exitJumpTo(ip: "10.0.0.2", waitMs: 5000))
    let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(object["op"] as? String == "exitnode.jumpto")
    #expect(object["ip"] as? String == "10.0.0.2" && object["wait_ms"] as? Int == 5000)
    #expect(object.count == 3, "unset arguments are left out")
    let ops = ProviderOp.allCases.map(\.rawValue)
    #expect(ops == ["status", "connect", "disconnect", "exitnode.status", "exitnode.offer", "exitnode.jumpto",
                    "exitnode.comeback", "localaccess", "ping", "accounts", "accounts.add", "accounts.use",
                    "accounts.remove", "accounts.rename", "diagnostics", "host.memory"])
}

@MainActor
@Test func connectStartsTheTunnelThenTheDevice() async throws {
    let tunnel = FakeTunnel(.disconnected)
    // Right after start the core is up but its device is not connected yet.
    tunnel.fake.replies[.status] = #"{"ok":true,"running":true,"device_running":false}"#
    tunnel.fake.replies[.connect] = #"{"ok":true,"notice":"connected to hub"}"#
    let c = makeController(tunnel)
    await c.load()
    // While the extension is down the controller reports a stopped tunnel
    // without asking it anything.
    #expect(c.status?.running == true && c.status?.deviceRunning == false)
    #expect(tunnel.fake.requests.isEmpty)

    let notice = try await c.connect()
    #expect(tunnel.starts == 1)
    // The tunnel's state change also refreshes on its own, so count the
    // status reads loosely; connect follows the first one.
    #expect(tunnel.fake.ops.first == .status && tunnel.fake.ops.filter { $0 != .status } == [.connect])
    #expect(notice == "connected to hub")

    // Already up and connected: no second start, no connect op.
    tunnel.fake.replies[.status] = connectedStatus
    tunnel.fake.requests = []
    try await c.connect()
    #expect(tunnel.starts == 1 && tunnel.fake.ops.allSatisfy { $0 == .status })
    #expect(c.status?.deviceRunning == true && c.tunnelStatus == .connected)

    c.disconnect()
    #expect(tunnel.stops == 1 && c.tunnelStatus == .disconnected)
    await c.refresh()
    #expect(c.status?.deviceRunning == false)
    // The offline status keeps the core's last settings.
    #expect(c.status?.exitNodeState?.supported == true && c.status?.exitNodeState?.candidates.isEmpty == true)
}

@MainActor
@Test func connectFailsWithTheCoresError() async {
    let tunnel = FakeTunnel(.connected)
    tunnel.fake.replies[.status] = #"{"ok":true,"running":true,"device_running":false}"#
    tunnel.fake.replies[.connect] = #"{"ok":false,"error":"no configuration"}"#
    let c = makeController(tunnel)
    await c.load()
    await #expect(throws: ControlError.refused("no configuration")) { try await c.connect() }
}

@MainActor
@Test func exitNodeJumpTo() async throws {
    let tunnel = FakeTunnel(.connected)
    tunnel.fake.replies[.status] = connectedStatus
    tunnel.fake.replies[.exitJumpTo] = #"{"ok":true,"notice":"","state":{"supported":true,"client_supported":true,"using":{"ip":"10.6.85.99","hostname":"mini","state":"active","path":"direct","since":5}}}"#
    let c = makeController(tunnel)
    await c.load()
    let notice = try await c.jumpTo(ip: "10.6.85.99")
    #expect(notice == "")
    let sent = try #require(tunnel.fake.requests.last)
    #expect(sent == ProviderRequest(op: .exitJumpTo, ip: "10.6.85.99", waitMs: 5000))

    let reply = try await c.send(.exitJumpTo(ip: "10.6.85.99", waitMs: 0), as: ExitNodeResponse.self)
    #expect(reply.ok && reply.state.using?.state == "active")

    try await c.comeBack()
    #expect(tunnel.fake.ops.last == .exitComeback)

    tunnel.fake.replies[.exitJumpTo] = #"{"ok":false,"error":"peer is not an exit node","state":{}}"#
    await #expect(throws: ControlError.refused("peer is not an exit node")) {
        try await c.jumpTo(ip: "10.6.85.50")
    }
}

@MainActor
@Test func localAccessToggle() async throws {
    let tunnel = FakeTunnel(.connected)
    tunnel.fake.replies[.status] = connectedStatus
    let c = makeController(tunnel)
    await c.load()
    #expect(c.status?.localAccess == false)

    try await c.setLocalAccess(true)
    #expect(tunnel.fake.requests.last == .localAccess(true))
    #expect(c.status?.localAccess == true, "the switch follows at once, before the next poll")

    try await c.setLocalAccess(false)
    #expect(tunnel.fake.requests.last == ProviderRequest(op: .localAccess, enabled: false))
    #expect(c.status?.localAccess == false)

    // With the extension down there is no core to change it.
    c.disconnect()
    await #expect(throws: ControlError.tunnelNotRunning) { try await c.setLocalAccess(true) }
}

@MainActor
@Test func pollingCadence() async {
    let tunnel = FakeTunnel(.connected)
    tunnel.fake.replies[.status] = connectedStatus
    let clock = StepClock()
    let c = makeController(tunnel, clock: clock)
    await c.load()
    let before = tunnel.fake.requests.count

    // Closed menu: one status read, then a 4 s wait.
    c.startPolling()
    await settle { clock.requested.count == 1 }
    #expect(clock.requested == [.seconds(4)])
    #expect(tunnel.fake.requests.count == before + 1)

    // Opening the menu reads at once and then every second.
    c.isMenuOpen = true
    await settle { clock.requested.count == 2 }
    #expect(clock.requested.last == .seconds(1))
    #expect(tunnel.fake.requests.count == before + 2)
    clock.tick()
    await settle { clock.requested.count == 3 }
    #expect(clock.requested.last == .seconds(1))
    #expect(tunnel.fake.requests.count == before + 3, "the replaced loop stopped")

    // Closing it falls back to 4 s.
    c.isMenuOpen = false
    await settle { clock.requested.count == 4 }
    #expect(clock.requested.last == .seconds(4))
    #expect(c.pollInterval == .seconds(4))

    c.stopPolling()
    clock.tick()
    for _ in 0..<50 { await Task.yield() }
    #expect(clock.requested.count == 4, "no reads after stopPolling")
    #expect(tunnel.fake.ops.allSatisfy { $0 == .status })
}

@MainActor
@Test func noConfigurationIsDaemonDown() async {
    let c = TunnelController(loader: { _ in throw ControlError.notInstalled("declined") })
    await c.load()
    #expect(c.status == nil && c.loadError == "declined")
    await #expect(throws: ControlError.notInstalled("declined")) { try await c.connect() }
}

@MainActor
@Test func accountsAndPing() async throws {
    let tunnel = FakeTunnel(.connected)
    tunnel.fake.replies[.accountsUse] = #"{"ok":true,"notice":"switching","accounts":[{"id":"a","name":"Home"},{"id":"b","name":"Work","active":true}]}"#
    tunnel.fake.replies[.ping] = #"{"ok":false,"error":"another ping is already running; try again shortly","results":null}"#
    let c = makeController(tunnel)
    await c.load()
    let resp = try await c.useAccount(id: "b")
    #expect(resp.notice == "switching" && c.accounts.map(\.name) == ["Home", "Work"])
    #expect(tunnel.fake.requests.last == .accountsUse(id: "b"))
    // A busy ping is a result, not a failure, as the daemon's /api/ping.
    let pr = try await c.ping(ip: "10.6.85.97", count: 1, timeoutMs: 1000)
    #expect(pr.error.hasPrefix("another ping") && pr.results.isEmpty)
    #expect(tunnel.fake.requests.last == ProviderRequest(op: .ping, ip: "10.6.85.97", count: 1, timeoutMs: 1000))
}

@MainActor
@Test func slowStartWaitsForTheSystem() async throws {
    // startVPNTunnel returns before the status notification: the tunnel
    // still reads disconnected for a few steps, then connecting, then up.
    let tunnel = FakeTunnel(.disconnected)
    tunnel.startSequence = [.disconnected, .disconnected, .disconnected, .connecting, .connecting, .connected]
    tunnel.fake.replies[.status] = connectedStatus
    let c = makeController(tunnel)
    await c.load()
    let notice = try await c.connect()
    #expect(notice == "" && tunnel.starts == 1 && c.tunnelStatus == .connected)
}

@MainActor
@Test func failedStartReportsTunnelNotRunning() async {
    // Seen starting, then stopped again by the system: the extension failed.
    let tunnel = FakeTunnel(.disconnected)
    tunnel.startSequence = [.connecting, .connecting, .disconnected]
    let c = makeController(tunnel)
    await c.load()
    await #expect(throws: ControlError.tunnelNotRunning) { try await c.connect() }

    // Never picked up at all: gives up after the grace period.
    tunnel.startSequence = [.disconnected]
    await #expect(throws: ControlError.tunnelNotRunning) { try await c.connect() }
    #expect(tunnel.starts == 2)
}

@MainActor
@Test func startTimesOut() async {
    // Stuck connecting: Connect gives up after startTimeout.
    let tunnel = FakeTunnel(.disconnected)
    tunnel.startSequence = [.connecting]
    let c = makeController(tunnel)
    await c.load()
    await #expect(throws: ControlError.startTimedOut) { try await c.connect() }
}

@MainActor
@Test func connectWaitsOutAStop() async throws {
    // Connect clicked while the last stop is still running: start only once
    // the stop has finished, or the start is lost.
    let tunnel = FakeTunnel(.disconnecting)
    tunnel.stopSequence = []
    tunnel.fake.replies[.status] = connectedStatus
    let c = TunnelController(loader: { _ in tunnel }, sleep: { _ in
        await MainActor.run {
            if tunnel.status == .disconnecting { tunnel.set(.disconnected) }
        }
    })
    await c.load()
    try await c.connect()
    #expect(tunnel.startedFrom == [.disconnected] && c.tunnelStatus == .connected)
}

@MainActor
@Test func removedConfigurationIsLoadedAgain() async throws {
    // The configuration was removed in System Settings since launch: Connect
    // loads (or creates) it again and starts that one.
    let stale = FakeTunnel(.disconnected)
    stale.startError = ControlError.configurationGone
    let fresh = FakeTunnel(.disconnected)
    fresh.fake.replies[.status] = connectedStatus
    var loads = 0
    let c = TunnelController(loader: { _ in
        loads += 1
        return loads == 1 ? stale : fresh
    }, sleep: { _ in await Task.yield() })
    await c.load()
    try await c.connect()
    #expect(loads == 2 && stale.starts == 1 && fresh.starts == 1 && c.tunnelStatus == .connected)
}

@MainActor
@Test func quitWaitsForTheStop() async {
    let tunnel = FakeTunnel(.connected)
    tunnel.fake.replies[.status] = connectedStatus
    tunnel.stopSequence = [.disconnecting, .disconnecting, .disconnected]
    let c = makeController(tunnel)
    await c.load()
    await c.disconnectAndWait()
    #expect(tunnel.stops == 1 && c.tunnelStatus == .disconnected)

    // A stop that never completes is waited on for stopTimeout at most.
    let stuck = FakeTunnel(.connected)
    stuck.stopSequence = [.disconnecting]
    let c2 = makeController(stuck)
    await c2.load()
    await c2.disconnectAndWait()
    #expect(stuck.stops == 1 && c2.tunnelStatus == .disconnecting)
}

@MainActor
@Test func offlineStatusBeforeAnyRead() async {
    // Fresh launch with the tunnel down: exit-node state is empty, not
    // missing (which would read as a core too old to support it).
    let tunnel = FakeTunnel(.disconnected)
    let c = makeController(tunnel)
    await c.load()
    #expect(c.status?.exitNodeState == ExitNodeStatus())
}

@MainActor
@Test func claimShowsUntilSignedInAndConnectPassesTheConfig() async throws {
    let tunnel = FakeTunnel(.disconnected)
    tunnel.fake.replies[.status] = connectedStatus
    let c = makeController(tunnel)
    // Not signed in, no VPN configuration loaded yet: the claim alone shows.
    c.claim = ClaimStatus(url: "https://console.wantastic.app/#desktop?claim_public_key=k", publicKey: "k")
    await c.refresh()
    #expect(c.status?.claim?.publicKey == "k")
    await c.load()
    #expect(c.status?.claim?.url.hasSuffix("claim_public_key=k") == true && c.status?.deviceRunning == false)

    // Claimed: the claim goes and the tunnel starts with the new config. A
    // first start that fails keeps the config for the next Connect.
    c.claim = nil
    tunnel.startError = ControlError.notInstalled("declined")
    await #expect(throws: ControlError.self) { try await c.connect(config: #"{"server":"x"}"#) }
    try await c.connect()
    #expect(tunnel.startConfigs == [#"{"server":"x"}"#, #"{"server":"x"}"#])
    #expect(c.status?.claim == nil && c.status?.deviceRunning == true)

    // Once a start with it succeeded, later starts use the configuration the
    // core keeps.
    c.disconnect()
    try await c.connect()
    #expect(tunnel.startConfigs == [#"{"server":"x"}"#, #"{"server":"x"}"#, nil])
}

@MainActor
@Test func launchLoadsButNeverCreatesTheConfiguration() async throws {
    // No VPN configuration yet: launch only looks (no "Add VPN
    // Configurations" prompt), shows the tunnel down with Connect, and the
    // first Connect creates it.
    let tunnel = FakeTunnel(.disconnected)
    tunnel.fake.replies[.status] = connectedStatus
    var loads: [Bool] = []
    var exists = false
    let c = TunnelController(loader: { create in
        loads.append(create)
        if create { exists = true }
        return exists ? tunnel : nil
    }, sleep: { _ in await Task.yield() })
    await c.load()
    #expect(loads == [false] && c.loadError == nil && c.tunnelStatus == .invalid)
    #expect(c.status?.running == true && c.status?.deviceRunning == false && c.status?.claim == nil)
    // Not signed in yet: the claim shows on the same synthesized status.
    c.claim = ClaimStatus(url: "https://console.wantastic.app/#desktop?claim_public_key=k", publicKey: "k")
    await c.refresh()
    #expect(c.status?.claim?.publicKey == "k")
    c.claim = nil

    try await c.connect()
    #expect(loads == [false, true] && tunnel.starts == 1 && c.tunnelStatus == .connected)
    // Loaded now: later loads and connects do not ask again.
    await c.load()
    #expect(loads == [false, true])
}

@MainActor
@Test func signInConfigIsDroppedOnceTheTunnelCameUp() async throws {
    // The first start after sign-in times out but the tunnel comes up later
    // (or is started from System Settings): the core saved the sign-in's
    // configuration, so later Connects must not pass it again and undo an
    // account switch made since.
    let tunnel = FakeTunnel(.disconnected)
    tunnel.startSequence = [.connecting]
    tunnel.fake.replies[.status] = connectedStatus
    let c = makeController(tunnel)
    await c.load()
    await #expect(throws: ControlError.startTimedOut) { try await c.connect(config: #"{"server":"x"}"#) }
    tunnel.set(.connected)
    c.disconnect()
    tunnel.startSequence = [.connected]
    try await c.connect()
    #expect(tunnel.startConfigs == [#"{"server":"x"}"#, nil])
}

@MainActor
@Test func signInConfigIsDroppedOnceTheCoreKeepsOne() async throws {
    // A start that failed outright keeps the sign-in's configuration only
    // while the core has none saved (config.conf).
    let tunnel = FakeTunnel(.disconnected)
    tunnel.fake.replies[.status] = connectedStatus
    var signedIn = false
    let c = TunnelController(loader: { _ in tunnel }, needsStartConfig: { !signedIn }, sleep: { _ in
        await MainActor.run { tunnel.advance() }
        await Task.yield()
    })
    await c.load()
    tunnel.startError = ControlError.notInstalled("declined")
    await #expect(throws: ControlError.self) { try await c.connect(config: #"{"server":"x"}"#) }
    signedIn = true
    try await c.connect()
    #expect(tunnel.startConfigs == [#"{"server":"x"}"#, nil])
}

@MainActor
@Test func diagnosticsAreCopiedPrettyPrinted() async throws {
    let tunnel = FakeTunnel(.connected)
    tunnel.fake.replies[.status] = connectedStatus
    tunnel.fake.replies[.diagnostics] =
        #"{"ok":true,"running":true,"p2p":{"direct":0,"relay":9,"peers":[]},"log":["Core started"]}"#
    let c = makeController(tunnel)
    await c.load()
    let text = try await c.diagnostics()
    #expect(tunnel.fake.requests.last == .diagnostics)
    let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    #expect((object["log"] as? [String]) == ["Core started"])
    #expect(text.contains("\n"), "pretty-printed for a support ticket")
}

@MainActor
@Test func diagnosticsNeedTheTunnel() async {
    let c = makeController(FakeTunnel(.disconnected))
    await c.load()
    await #expect(throws: ControlError.tunnelNotRunning) { try await c.diagnostics() }
}
