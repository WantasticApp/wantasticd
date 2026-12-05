// UI-test fixtures: Debug builds only. The whole file is compiled out of
// Release (checked with strings/nm on a Release build), so the App Store
// binary carries none of it.
//
// Launch arguments (XCUIApplication.launchArguments):
//   -UITestFixtures      signed in, the declaration accepted, a fake tunnel
//                        (8 peers, exit nodes, two accounts) and a signed-in
//                        console with fake data. Nothing touches the network,
//                        the Keychain, the App Group or NETunnelProviderManager.
//   -UITestConnected     the tunnel starts connected (else disconnected).
//   -UITestDark / -UITestLight   force the colour scheme.
//   -UITestReduceMotion  take the Reduce Motion branch of every animation.
// The redesign's states (ios/UI_REDESIGN.md section 14):
//   -UITestOnboarding        first run: the declaration, then sign-in (no
//                            claim wait, nothing recorded in the defaults).
//   -UITestConsoleSignedOut  the console starts signed out.
//   -UITestNoInternet        the hub is unreachable (Home's "No internet").
//   -UITestExitDown          an offline exit node is in use.
//   -UITestNoVPNConfig       the VPN configuration is missing (Home's "Allow").
//   -UITestError             an op failed (Home's error card, Try again).
//   -UITestNoStorage         with -UITestOnboarding: sign-in's "shared
//                            storage is not available" error.
#if DEBUG
import Foundation
import WantasticConsole
import WantasticConsoleAPI
import WantasticControl
import WantasticKit

@MainActor
final class UITestFixture {
    static let launchArgument = "-UITestFixtures"

    /// The fixture when the app was launched with `-UITestFixtures`.
    static let current: UITestFixture? = {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains(launchArgument) else { return nil }
        return UITestFixture(args: args)
    }()

    /// Home's settings in UI tests: a separate store, emptied at launch, so
    /// a dismissed card in one test never hides it in the next (and the
    /// simulator's own settings stay as they were).
    nonisolated(unsafe) static let defaults: UserDefaults? = {
        guard ProcessInfo.processInfo.arguments.contains("-UITestFixtures") else { return nil }
        let name = "app.wantastic.ios.uitests"
        UserDefaults.standard.removePersistentDomain(forName: name)
        return UserDefaults(suiteName: name)
    }()

    nonisolated static var forcesReduceMotion: Bool { ProcessInfo.processInfo.arguments.contains("-UITestReduceMotion") }

    /// nil: follow the system.
    nonisolated static var forcedDarkMode: Bool? {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-UITestDark") { return true }
        if args.contains("-UITestLight") { return false }
        return nil
    }

    let stateDir: URL
    let tunnel: FixtureTunnel
    let tenantID = "fixture-tenant"
    let email = "alex@example.com"
    let onboarding: Bool
    let consoleSignedOut: Bool
    let noVPNConfig: Bool
    let startError: Bool
    let noStorage: Bool

    private init(args: [String]) {
        onboarding = args.contains("-UITestOnboarding")
        consoleSignedOut = args.contains("-UITestConsoleSignedOut")
        noVPNConfig = args.contains("-UITestNoVPNConfig")
        startError = args.contains("-UITestError")
        noStorage = args.contains("-UITestNoStorage")
        let connected = args.contains("-UITestConnected")
        // A signed-in state directory: config.conf is what SignIn.isSignedIn
        // reads. First run: a separate, empty one.
        let name = onboarding ? "wantastic-uitest-onboarding" : "wantastic-uitest-state"
        stateDir = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        if onboarding { try? FileManager.default.removeItem(at: stateDir) }
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        if !onboarding {
            try? Data(#"{"fixture":true}"#.utf8).write(to: stateDir.appendingPathComponent(SignIn.configFileName))
        }
        let core = FixtureCore()
        if args.contains("-UITestNoInternet") { core.status.hubReachable = false }
        if args.contains("-UITestExitDown"), let c = core.status.exitNodeState?.candidates.first(where: { !$0.online }) {
            core.status.exitNodeState?.using = ExitUse(ip: c.ip, hostname: c.hostname, publicKey: c.publicKey,
                                                       state: "active", path: c.path,
                                                       since: Int64(Date().timeIntervalSince1970))
        }
        let status: TunnelStatus = noVPNConfig ? .invalid : (connected ? .connected : .disconnected)
        tunnel = FixtureTunnel(core: core, status: status)
    }

    /// The controller's loader: the fake tunnel instead of the system's.
    var loader: TunnelController.Loader {
        let tunnel = self.tunnel
        return { _ in tunnel }
    }

    /// Console services over a fake portal; the socket is never opened.
    func consoleServices() -> ConsoleServices {
        let endpoints = ConsoleEndpoints.production
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("wantastic-uitest-cache", isDirectory: true)
        let cache = ResponseCache(root: cacheRoot)
        let connection = ConsoleConnection(makeTransport: { _ in FixtureDeadTransport() })
        return ConsoleServices(endpoints: endpoints, tokens: MemoryTokenStore(),
                               http: ConsoleHTTP(endpoints: endpoints, http: FixtureHTTP(), userAgent: "UITest"),
                               cache: cache, connection: connection,
                               api: FixturePortalAPI(thisDeviceKey: FixtureCore.thisDeviceKey, email: email))
    }
}

// MARK: - The tunnel

/// The core's state, answered op by op as the real core would (same JSON,
/// decoded by the real decoders). Switches, exit nodes and accounts change
/// it, so a refresh never snaps a switch back.
@MainActor
final class FixtureCore {
    static let thisDeviceKey = "dGhpcy1pcGhvbmUta2V5LWZpeHR1cmUtMDAwMDAwMDA="

    var status: StatusResponse
    var accounts: [Account] = [
        Account(id: "a1", name: "Personal", active: true, address: "10.255.0.12"),
        Account(id: "a2", name: "Work", active: false, address: "10.80.0.4"),
    ]
    /// Status reads so far: one peer finds its direct path after a few, so
    /// the Peers tab shows a badge change.
    private var reads = 0

    init() {
        let now = Int64(Date().timeIntervalSince1970)
        func peer(_ n: Int, _ host: String, _ ip: String, _ endpoint: String, _ state: String, _ age: Int64,
                  _ rx: UInt64, _ tx: UInt64) -> PeerInfo {
            PeerInfo(publicKey: String(format: "peer%02d", n) + String(repeating: "x", count: 36) + "=",
                     assignedIP: ip, hostname: host, endpoint: endpoint, rxBytes: rx, txBytes: tx, isP2P: true,
                     p2pState: state, lastHandshake: age < 0 ? 0 : now - age)
        }
        let peers = [
            peer(1, "nyc-exit", "10.255.0.2", "203.0.113.10:41641", "established", 20, 48_200_000, 3_100_000),
            peer(2, "paris-vps", "10.255.0.3", "", "failed", 45, 9_800_000, 1_200_000),
            peer(3, "home-router", "10.255.0.4", "198.51.100.7:51820", "established", 12, 220_000_000, 18_000_000),
            peer(4, "build-server", "10.255.0.5", "", "trying", 30, 1_400_000, 600_000),
            peer(5, "alex-macbook", "10.255.0.6", "192.168.1.23:41641", "established", 8, 5_600_000, 7_900_000),
            peer(6, "nas", "10.255.0.7", "", "failed", 95, 760_000, 90_000),
            peer(7, "old-laptop", "10.255.0.8", "", "", 7_200, 12_000, 4_000),
            peer(8, "office-printer", "10.255.0.9", "", "", -1, 0, 0),
        ]
        let exit = ExitNodeStatus(
            supported: true, offering: false, backend: "userspace", clientSupported: true,
            candidates: [
                ExitCandidate(ip: "10.255.0.2", hostname: "nyc-exit", publicKey: peers[0].publicKey, path: "direct",
                              offers: "yes", online: true),
                ExitCandidate(ip: "10.255.0.3", hostname: "paris-vps", publicKey: peers[1].publicKey, path: "relay",
                              offers: "yes", online: true),
                ExitCandidate(ip: "10.255.0.8", hostname: "old-laptop", publicKey: peers[6].publicKey,
                              path: "relay", offers: "yes", online: false),
            ])
        status = StatusResponse(tunMode: true, tunName: "utun4", running: true, deviceRunning: true,
                                localAccess: false, ips: ["10.255.0.12/16"], pubKey: Self.thisDeviceKey,
                                rxBytes: 182_400_000, txBytes: 24_300_000, peers: peers, exitNodeState: exit,
                                version: "1.0.90", serverEndpoint: "hub.wantastic.app:51820", gateway: "10.255.0.1",
                                tunnelStartedAt: now - 3_600, startedAt: now - 3_600, uptimeSec: 3_600,
                                hubLastHandshake: now - 15, hubHandshakeAgeSec: 15, hubReachable: true)
    }

    func answer(_ request: ProviderRequest) async -> Data {
        switch request.op {
        case .status:
            reads += 1
            status.rxBytes += 48_000
            status.txBytes += 6_500
            if reads >= 4, let i = status.peers.firstIndex(where: { $0.hostname == "build-server" }) {
                status.peers[i].p2pState = "established"
                status.peers[i].endpoint = "203.0.113.55:41641"
            }
            return encode(status)
        case .exitStatus:
            return encode(ExitNodeResponse(ok: true, state: status.exitNodeState ?? ExitNodeStatus()))
        case .exitOffer:
            try? await Task.sleep(for: .milliseconds(400))
            status.exitNodeState?.offering = request.enabled ?? false
            status.exitNode = request.enabled ?? false
            return encode(ControlReply(ok: true))
        case .localAccess:
            try? await Task.sleep(for: .milliseconds(400))
            status.localAccess = request.enabled ?? false
            return encode(ControlReply(ok: true))
        case .exitJumpTo:
            try? await Task.sleep(for: .milliseconds(700))
            guard let ip = request.ip, let c = status.exitNodeState?.candidates.first(where: { $0.ip == ip }) else {
                return encode(ControlReply(ok: false, error: "no such exit node"))
            }
            status.exitNodeState?.using = ExitUse(ip: c.ip, hostname: c.hostname, publicKey: c.publicKey, state: "active",
                                                  path: c.path, since: Int64(Date().timeIntervalSince1970))
            return encode(ControlReply(ok: true))
        case .exitComeback:
            try? await Task.sleep(for: .milliseconds(300))
            status.exitNodeState?.using = nil
            return encode(ControlReply(ok: true))
        case .ping:
            try? await Task.sleep(for: .milliseconds(request.ip == nil ? 900 : 300))
            if let ip = request.ip, ip == status.gateway {
                // The gateway (Home's latency probe) always answers.
                let r = PingResult(target: ip, ip: ip, path: "server", sent: 1, received: 1, minMs: 17, avgMs: 18.4,
                                   maxMs: 20, jitterMs: 0.6)
                return encode(PingResponse(count: 1, timeoutMs: 1000, results: [r]))
            }
            let targets = status.peers.filter { request.ip == nil || $0.assignedIP == request.ip }
            let count = request.count ?? 1
            let results = targets.map { p -> PingResult in
                // The idle peers never answer: "ping all" ends with a warning.
                let answers = !p.p2pState.isEmpty || p.hostname == "paris-vps"
                let base = p.p2pState == "established" ? 11.0 : 38.0
                let jitter = Double(abs(p.publicKey.hashValue) % 7)
                return PingResult(target: p.assignedIP, hostname: p.hostname, ip: p.assignedIP, publicKey: p.publicKey,
                                  path: p.p2pState == "established" ? "direct" : "relay", endpoint: p.endpoint,
                                  p2pState: p.p2pState, lastHandshake: p.lastHandshake, sent: count,
                                  received: answers ? count : 0, lossPct: answers ? 0 : 100,
                                  minMs: answers ? base + jitter - 1 : 0, avgMs: answers ? base + jitter : 0,
                                  maxMs: answers ? base + jitter + 2 : 0, jitterMs: answers ? 0.8 : 0)
            }
            return encode(PingResponse(count: count, intervalMs: Int64(request.intervalMs ?? 0),
                                       timeoutMs: Int64(request.timeoutMs ?? 1000), results: results))
        case .accounts:
            return encode(AccountsResponse(ok: true, accounts: accounts))
        case .accountsUse:
            for i in accounts.indices { accounts[i].active = accounts[i].id == request.id }
            return encode(AccountsResponse(ok: true, accounts: accounts))
        case .accountsRename:
            if let i = accounts.firstIndex(where: { $0.id == request.id }) { accounts[i].name = request.name ?? "" }
            return encode(AccountsResponse(ok: true, accounts: accounts))
        case .accountsRemove:
            accounts.removeAll { $0.id == request.id && !$0.active }
            return encode(AccountsResponse(ok: true, accounts: accounts))
        case .accountsAdd:
            return encode(AccountsResponse(ok: false, error: "Adding an account is not available in UI tests.",
                                           accounts: accounts))
        case .diagnostics:
            return Data(#"{"ok":true,"fixture":true,"log":["fixture core"],"peers":8}"#.utf8)
        case .hostMemory:
            return encode(HostMemory(ok: true, physFootprint: 21_500_000, available: 28_000_000))
        case .connect, .disconnect:
            return encode(ControlReply(ok: true))
        }
    }

    private func encode<T: Encodable>(_ value: T) -> Data {
        (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
    }
}

/// The VPN connection: Connect goes connecting → connected after a moment,
/// Disconnect disconnecting → disconnected, as NEVPNStatus would.
@MainActor
final class FixtureTunnel: TunnelManaging, ProviderMessaging {
    let core: FixtureCore
    private(set) var status: TunnelStatus
    var onStatusChange: (@MainActor (TunnelStatus) -> Void)?
    var messaging: any ProviderMessaging { self }

    init(core: FixtureCore, status: TunnelStatus) {
        self.core = core
        self.status = status
    }

    func start(config: String?) async throws {
        set(.connecting)
        Task {
            try? await Task.sleep(for: .milliseconds(1200))
            if status == .connecting { set(.connected) }
        }
    }

    func stop() {
        set(.disconnecting)
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            if status == .disconnecting { set(.disconnected) }
        }
    }

    func send(_ message: Data, timeout: Duration) async throws -> Data {
        let request = try JSONDecoder().decode(ProviderRequest.self, from: message)
        return await core.answer(request)
    }

    private func set(_ s: TunnelStatus) {
        status = s
        onStatusChange?(s)
    }
}

// MARK: - The console

/// The console's reads from fixtures; writes succeed (deletion included,
/// although the UI tests always cancel before it).
final class FixturePortalAPI: PortalAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var peerList: [Peer]
    private let email: String

    init(thisDeviceKey: String, email: String) {
        self.email = email
        let now = Date()
        // Same names and order as before (the UI tests read them); the keys
        // join the fixture tunnel's peers, and the device pages read the
        // stored snapshots of DeviceFixtures.swift.
        func device(_ id: String, _ name: String, key: String, ip: String, online: Bool, seen: TimeInterval = 0,
                    rx: Int64 = 0, tx: Int64 = 0, family: String = "", os: String = "", vendor: String = "",
                    model: String = "", ports: [DiscoveredPort] = [], winbox: Bool = false, endpoint: String = "",
                    country: String = "") -> Peer {
            var p = Peer(id: id, name: name, publicKey: key, assignedIp: ip, isOnline: online,
                         lastSeenAt: now.addingTimeInterval(-seen), rxBytes: rx, txBytes: tx)
            p.deviceFamily = family
            p.clientType = family.isEmpty ? "" : "wantasticd"
            p.discoveredPorts = ports
            p.hasWinbox = winbox
            p.endpoint = endpoint
            p.endpointCountryCode = country
            p.endpointCountryName = country == "DE" ? "Germany" : (country == "US" ? "United States" : "")
            p.createdAt = now.addingTimeInterval(-86_400 * 40)
            p.viewerCanWrite = true
            p.notes = id == "p3" ? "Rack 2, top shelf. Uplink on ether1." : ""
            if !os.isEmpty {
                p.fingerprint = try? JSONDecoder.console.decode(OSFingerprint.self, from: Data(
                    #"{"os_family":"\#(os)","vendor":"\#(vendor)","model":"\#(model)"}"#.utf8))
            }
            return p
        }
        let key = FixtureDeviceAPI.peerKey
        peerList = [
            device("p-this", "Alex's iPhone", key: thisDeviceKey, ip: "10.255.0.12", online: true,
                   rx: 182_400_000, tx: 24_300_000, family: "ios", os: "iOS", vendor: "Apple"),
            device("p1", "nyc-exit", key: key(1), ip: "10.255.0.2", online: true, rx: 48_200_000, tx: 3_100_000,
                   family: "linux", os: "Linux", endpoint: "203.0.113.10:41641", country: "US"),
            device("p2", "paris-vps", key: key(2), ip: "10.255.0.3", online: true, family: "linux", os: "Linux"),
            device("p3", "home-router", key: key(3), ip: "10.255.0.4", online: true, rx: 220_000_000, tx: 18_000_000,
                   family: "routeros", os: "RouterOS", vendor: "MikroTik", model: "hAP ax³",
                   ports: [DiscoveredPort(port: 80, service: "http"), DiscoveredPort(port: 8291, service: "winbox"),
                           DiscoveredPort(port: 22, service: "ssh")],
                   winbox: true, endpoint: "198.51.100.7:51820", country: "DE"),
            device("p4", "build-server", key: key(4), ip: "10.255.0.5", online: true, family: "linux", os: "Ubuntu",
                   vendor: "Canonical"),
            device("p5", "alex-macbook", key: key(5), ip: "10.255.0.6", online: true, rx: 5_600_000, tx: 7_900_000,
                   family: "macos", os: "macOS", vendor: "Apple", model: "MacBook Pro"),
            device("p6", "nas", key: key(6), ip: "10.255.0.7", online: false, seen: 5_400, family: "linux", os: "Linux"),
            device("p7", "old-laptop", key: "", ip: "10.255.0.8", online: false, seen: 86_400 * 3),
            // Added for the device pages: Remote Desktop and a 5G router.
            device("p8", "design-pc", key: key(7), ip: "10.255.0.10", online: true, family: "windows", os: "Windows",
                   vendor: "Microsoft"),
            device("p9", "office-5g", key: key(8), ip: "10.255.0.11", online: true, family: "openwrt", os: "OpenWrt",
                   vendor: "Quectel", model: "RM520N-GL",
                   ports: [DiscoveredPort(port: 443, service: "https", isWebpage: true)]),
        ]
    }

    func login(_ request: LoginRequest) async throws -> LoginResponse {
        LoginResponse(success: true, sessionToken: "fixture", tenantId: "fixture-tenant")
    }
    func send2FACode(tenantID: String, channel: String) async throws -> Send2FACodeReply {
        try JSONDecoder.console.decode(Send2FACodeReply.self, from: Data(#"{"success":true}"#.utf8))
    }
    func requestPasswordReset(email: String, captchaID: String, captchaAnswer: String) async throws -> PasswordResetStart {
        PasswordResetStart(success: true, resetToken: "r", phoneMasked: "***-1234")
    }
    func verifyResetCode(resetToken: String, code: String) async throws -> PasswordResetStep {
        PasswordResetStep(success: true, verifiedToken: "v")
    }
    func resetPassword(verifiedToken: String, newPassword: String) async throws -> PasswordResetStep {
        PasswordResetStep(success: true)
    }

    func dashboardSummary() async throws -> DashboardSummary {
        try? await Task.sleep(for: .milliseconds(600))
        let now = Date()
        let bars = (0..<30).map { day in
            FleetUptimeBar(slotStart: now.addingTimeInterval(-Double(day) * 86_400), score: day == 4 ? 0.82 : 0.995,
                           status: "up", totalPeers: 8, onlinePeers: 6)
        }
        var summary = DashboardSummary(peersTotal: 8, peersOnline: 6, bytesRx: 3_400_000_000, bytesTx: 610_000_000,
                                       uptime: FleetUptime(windowDays: 30, overallPercent: 99.1, bars: bars, onlineNow: 6),
                                       subscription: SubscriptionSummary(tier: .standard, status: "active"))
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let activity = """
        [{"id":"a1","type":"ssh","title":"SSH session on home-router","subtitle":"alex@example.com","state":"ended","timestampMs":\(ms - 1_800_000)},
         {"id":"a2","type":"login","title":"Console sign-in","subtitle":"Safari on Mac","state":"ended","timestampMs":\(ms - 7_200_000)}]
        """
        summary.activity = (try? JSONDecoder.console.decode([DashboardActivity].self, from: Data(activity.utf8))) ?? []
        return summary
    }
    func peers() async throws -> [Peer] {
        try? await Task.sleep(for: .milliseconds(500))
        return lock.withLock { peerList }
    }
    func peer(id: String) async throws -> Peer {
        guard let p = lock.withLock({ peerList.first { $0.id == id } }) else { throw ConsoleError.refused("not found") }
        return p
    }
    func peerStats(id: String) async throws -> PeerStats {
        let p = try await peer(id: id)
        return PeerStats(peerId: id, rxBytes: p.rxBytes, txBytes: p.txBytes, isOnline: p.isOnline)
    }
    func account() async throws -> AccountInfo {
        try? await Task.sleep(for: .milliseconds(400))
        return AccountInfo(accountId: "acc-1", tenantId: "fixture-tenant", fullName: "Alex Example", email: email,
                           tier: .standard, peerCount: 8, maxPeers: 25)
    }
    func subscription() async throws -> SubscriptionStatus {
        SubscriptionStatus(tier: .standard, status: "active", currentPeriodEnd: Date().addingTimeInterval(86_400 * 18))
    }
    func cachedReply(_ key: ReadKey) async -> (data: Data, savedAt: Date)? { nil }
    func renamePeer(id: String, name: String) async throws {
        lock.withLock {
            if let i = peerList.firstIndex(where: { $0.id == id }) { peerList[i].name = name }
        }
    }
    func removePeer(id: String) async throws { lock.withLock { peerList.removeAll { $0.id == id } } }
    func setPeerNotes(id: String, notes: String) async throws {
        lock.withLock {
            if let i = peerList.firstIndex(where: { $0.id == id }) { peerList[i].notes = notes }
        }
    }
    func setPeerNotification(id: String, enabled: Bool) async throws -> Bool { enabled }
    func ping(id: String, count: Int) async throws -> PingSummary {
        try? await Task.sleep(for: .milliseconds(500))
        return PingSummary(sent: count, received: count, averageMs: 14.5, lossPercent: 0)
    }
    func deleteAccount(confirmEmail: String, password: String) async throws {
        try? await Task.sleep(for: .milliseconds(600))
    }
    func subscribe(peerID: String) async {}
    func unsubscribe(peerID: String) async {}
}

/// The console socket is never opened in fixture mode.
struct FixtureDeadTransport: ConsoleTransport {
    func send(_ text: String) async throws { throw ConsoleError.connectionLost }
    func receive() async throws -> String { throw ConsoleError.connectionLost }
    func close() async {}
}

/// No HTTP in fixture mode: every request answers an empty 200.
struct FixtureHTTP: HTTPTransport {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
#endif
