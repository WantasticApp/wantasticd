// UI fixtures for the Mac main window: Debug builds only, compiled out of
// Release (the whole file is inside `#if DEBUG`). They reuse the iOS
// fixtures' fake tunnel (ios/App/Support/UITestFixtures.swift) and add a
// console account whose devices join the tunnel's peers by public key, with
// stored WUSP snapshots for the device pages.
//
// Launch arguments:
//   -UITestFixtures         fixtures on: no real tunnel, claim key, Keychain
//                           item, console request or saved defaults.
//   -UITestConnected        the tunnel starts connected.
//   -UITestDark / -UITestLight   force the appearance.
//   -UITestSelect <item>    sidebar item (home, peers, devices, overview, …).
//   -UITestDevice <id>      open that console device (p1…p8).
//   -UITestTab <tab>        its device tab (overview, wifi, tools, …).
//   -UITestPeer <name>      select that tunnel peer (Peers).
// Arabic: WANTASTIC_LANG=ar in the environment.
#if DEBUG
import AppKit
import Foundation
import WantasticConsole
import WantasticConsoleAPI
import WantasticControl
import WantasticDevicePages
import WantasticKit
import WantasticMacUI

@MainActor
enum MacFixture {
    static var isOn: Bool { UITestFixture.current != nil }

    static func argument(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static var forcedAppearance: NSAppearance? {
        guard let dark = UITestFixture.forcedDarkMode else { return nil }
        return NSAppearance(named: dark ? .darkAqua : .aqua)
    }

    nonisolated static func peerKey(_ n: Int) -> String { FixtureDeviceAPI.peerKey(n) }

    /// Console services over the Mac fixture portal; the socket never opens.
    static func consoleServices() -> ConsoleServices {
        let endpoints = ConsoleEndpoints.production
        let cache = ResponseCache(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("wantastic-mac-uitest-cache", isDirectory: true))
        let connection = ConsoleConnection(makeTransport: { _ in FixtureDeadTransport() })
        return ConsoleServices(endpoints: endpoints, tokens: MemoryTokenStore(),
                               http: ConsoleHTTP(endpoints: endpoints, http: FixtureHTTP(), userAgent: "UITest"),
                               cache: cache, connection: connection, api: MacFixturePortal())
    }

    static func applyNavigation(_ model: MainWindowModel) {
        model.persistsSelection = false
        model.pagesAPIOverride = MacFixturePages()
        if let raw = argument("-UITestSelect"), let item = SidebarItem(rawValue: raw) { model.selection = item }
        if let id = argument("-UITestDevice") { model.openDevice(id) }
        if let raw = argument("-UITestTab"), let tab = DeviceTab(rawValue: raw) { model.pendingDeviceTab = tab }
        // A device tool sheet open for the screenshot (e.g. "ping").
        if let tool = argument("-UITestTool"), let id = argument("-UITestDevice") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                NotificationCenter.default.post(name: .wantasticDeviceTool, object: tool, userInfo: ["device": id])
            }
        }
        if let name = argument("-UITestPeer"),
           let peer = UITestFixture.current?.tunnel.core.status.peers.first(where: { $0.hostname == name }) {
            model.selection = .peers
            model.selectedPeerKey = peer.publicKey
        }
    }
}

/// The console's devices: the tunnel's peers (same public keys) with
/// systems, ports and a few offline ones.
final class MacFixturePortal: PortalAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Peer]

    init() {
        let now = Date()
        func device(_ id: String, _ name: String, key: String, ip: String, online: Bool, family: String, os: String,
                    vendor: String = "", model: String = "", ports: [DiscoveredPort] = [], winbox: Bool = false,
                    seen: TimeInterval = 0, endpoint: String = "", country: String = "") -> Peer {
            // Realistic, varied traffic per device (the Busiest devices chart
            // must show a spread, not five equal bars).
            let traffic: [String: (Int64, Int64)] = [
                "p-this": (2_840_000_000, 610_000_000), "p1": (14_600_000_000, 3_900_000_000),
                "p2": (420_000_000, 96_000_000), "p3": (6_300_000_000, 1_150_000_000),
                "p4": (3_100_000_000, 2_450_000_000), "p5": (910_000_000, 240_000_000),
                "p6": (0, 0), "p7": (57_000_000, 12_500_000), "p8": (1_740_000_000, 380_000_000),
                "p9": (22_400_000_000, 4_100_000_000), "p10": (780_000_000, 120_000_000), "p11": (5_200_000_000, 900_000_000),
            ]
            let (rx, tx) = traffic[id] ?? (150_000_000, 40_000_000)
            var p = Peer(id: id, name: name, publicKey: key, assignedIp: ip, isOnline: online,
                         lastSeenAt: now.addingTimeInterval(-seen), rxBytes: rx, txBytes: tx)
            p.deviceFamily = family
            p.clientType = "wantasticd"
            p.discoveredPorts = ports
            p.hasWinbox = winbox
            p.endpoint = endpoint
            p.endpointCountryCode = country
            p.endpointCountryName = country == "DE" ? "Germany" : (country == "US" ? "United States" : "")
            p.createdAt = now.addingTimeInterval(-86_400 * 40)
            p.viewerCanWrite = true
            p.allowedIps = [ip + "/32"] + (id == "p3" ? ["192.168.88.0/24"] : []) + (id == "p8" ? ["192.168.8.0/24"] : [])
            p.notes = id == "p3" ? "Rack 2, top shelf. Uplink on ether1." : ""
            p.fingerprint = try? JSONDecoder.console.decode(OSFingerprint.self, from: Data(
                #"{"os_family":"\#(os)","vendor":"\#(vendor)","model":"\#(model)"}"#.utf8))
            return p
        }
        list = [
            device("p-this", "Alex's Mac", key: "dGhpcy1pcGhvbmUta2V5LWZpeHR1cmUtMDAwMDAwMDA=", ip: "10.255.0.12", online: true, family: "macos",
                   os: "macOS", vendor: "Apple"),
            device("p1", "nyc-exit", key: MacFixture.peerKey(1), ip: "10.255.0.2", online: true, family: "linux", os: "Linux",
                   endpoint: "203.0.113.10:41641", country: "US"),
            device("p2", "paris-vps", key: MacFixture.peerKey(2), ip: "10.255.0.3", online: true, family: "linux", os: "Linux"),
            device("p3", "home-router", key: MacFixture.peerKey(3), ip: "10.255.0.4", online: true, family: "routeros",
                   os: "RouterOS", vendor: "MikroTik", model: "hAP ax³",
                   ports: [DiscoveredPort(port: 80, service: "http"), DiscoveredPort(port: 8291, service: "winbox"),
                           DiscoveredPort(port: 22, service: "ssh")],
                   winbox: true, endpoint: "198.51.100.7:51820", country: "DE"),
            device("p4", "build-server", key: MacFixture.peerKey(4), ip: "10.255.0.5", online: true, family: "linux",
                   os: "Ubuntu", vendor: "Canonical"),
            device("p5", "alex-macbook", key: MacFixture.peerKey(5), ip: "10.255.0.6", online: true, family: "macos",
                   os: "macOS", vendor: "Apple", model: "MacBook Pro"),
            device("p6", "nas", key: MacFixture.peerKey(6), ip: "10.255.0.7", online: false, family: "linux", os: "Linux",
                   seen: 5_400),
            device("p7", "design-pc", key: MacFixture.peerKey(7), ip: "10.255.0.8", online: true, family: "windows",
                   os: "Windows", vendor: "Microsoft"),
            device("p8", "office-5g", key: MacFixture.peerKey(8), ip: "10.255.0.9", online: true, family: "openwrt",
                   os: "OpenWrt", vendor: "Quectel", model: "RM520N-GL",
                   ports: [DiscoveredPort(port: 443, service: "https", isWebpage: true)]),
            device("p9", "olt-central", key: MacFixture.peerKey(9), ip: "10.255.0.50", online: true, family: "linux",
                   os: "Linux", vendor: "C-Data", model: "FD1608S-B1", ports: [DiscoveredPort(port: 22, service: "ssh")]),
            device("p10", "onu-bakery", key: MacFixture.peerKey(10), ip: "10.255.0.51", online: true, family: "linux",
                   os: "Linux", vendor: "ZTE", model: "F670L"),
            device("p11", "mesh-gw", key: MacFixture.peerKey(11), ip: "10.255.0.53", online: true, family: "openwrt",
                   os: "OpenWrt", vendor: "GL.iNet", model: "GL-MT6000",
                   ports: [DiscoveredPort(port: 80, service: "http"), DiscoveredPort(port: 22, service: "ssh")])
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
        let now = Date()
        // Oldest first: no history yet for the first days, then mostly up
        // with one bad and two patchy days.
        let bars = (0..<30).reversed().map { back -> FleetUptimeBar in
            let start = Calendar.current.startOfDay(for: now.addingTimeInterval(-Double(back) * 86_400))
            if back >= 24 { return FleetUptimeBar(slotStart: start, score: -1, status: "unknown") }
            let (score, status): (Double, String) = back == 9 ? (0.62, "degraded") : (back == 3 || back == 15 ? (0.93, "attention") : (0.998, "operational"))
            return FleetUptimeBar(slotStart: start, score: score, status: status, totalPeers: 9,
                                  onlinePeers: Int((9 * score).rounded()))
        }
        var summary = DashboardSummary(peersTotal: 9, peersOnline: 8, bytesRx: 3_400_000_000, bytesTx: 610_000_000,
                                       uptime: FleetUptime(windowDays: 30, overallPercent: 79.1, bars: bars, onlineNow: 8),
                                       subscription: SubscriptionSummary(tier: .standard, status: "active"))
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        var activity: [DashboardActivity] = []
        for i in 0..<7 {
            activity.append(DashboardActivity(id: "w\(i)", type: "winbox", title: "lux-hex Winbox · home-router", subtitle: "admin",
                                              state: i == 0 ? "active" : "ended", timestamp: ago(Double(12 + i * 25)),
                                              peerName: "home-router"))
        }
        activity.append(DashboardActivity(id: "s1", type: "ssh", title: "alex@build-server", subtitle: "10.255.0.12",
                                          timestamp: ago(40), peerName: "build-server"))
        activity.append(DashboardActivity(id: "s2", type: "ssh", title: "alex@build-server", subtitle: "10.255.0.12",
                                          timestamp: ago(200), peerName: "build-server"))
        activity.append(DashboardActivity(id: "l1", type: "login", title: "Wantastic · macOS", subtitle: "203.0.113.4",
                                          state: "active", timestamp: ago(3)))
        activity.append(DashboardActivity(id: "l2", type: "login", title: "Unknown · Unknown", subtitle: "Unknown",
                                          timestamp: ago(300)))
        activity.append(DashboardActivity(id: "l3", type: "login", title: "Safari · macOS", subtitle: "198.51.100.20",
                                          timestamp: ago(1_500)))
        activity.append(DashboardActivity(id: "s3", type: "ssh", title: "SSH · nas", subtitle: "nas", timestamp: ago(2_900),
                                          peerName: "nas"))
        summary.activity = activity
        return summary
    }
    func peers() async throws -> [Peer] { lock.withLock { list } }
    func peer(id: String) async throws -> Peer {
        guard let p = lock.withLock({ list.first { $0.id == id } }) else { throw ConsoleError.refused("not found") }
        return p
    }
    func peerStats(id: String) async throws -> PeerStats {
        let p = try await peer(id: id)
        return PeerStats(peerId: id, rxBytes: p.rxBytes, txBytes: p.txBytes, isOnline: p.isOnline)
    }
    func account() async throws -> AccountInfo {
        var info = AccountInfo(accountId: "acc-1", tenantId: "fixture-tenant", fullName: "Alex Example", email: "alex@example.com",
                               tier: .standard, twoFaMethod: "none", peerCount: 21, maxPeers: 25)
        info.accountName = "Example Networks"
        info.phone = "+1 555 0100"
        return info
    }
    func subscription() async throws -> SubscriptionStatus {
        SubscriptionStatus(tier: .standard, status: "active", currentPeriodEnd: Date().addingTimeInterval(86_400 * 18))
    }
    func cachedReply(_ key: ReadKey) async -> (data: Data, savedAt: Date)? { nil }
    func renamePeer(id: String, name: String) async throws {
        lock.withLock { if let i = list.firstIndex(where: { $0.id == id }) { list[i].name = name } }
    }
    func removePeer(id: String) async throws { lock.withLock { list.removeAll { $0.id == id } } }
    func setPeerNotes(id: String, notes: String) async throws {
        lock.withLock { if let i = list.firstIndex(where: { $0.id == id }) { list[i].notes = notes } }
    }
    func setPeerNotification(id: String, enabled: Bool) async throws -> Bool { enabled }
    func ping(id: String, count: Int) async throws -> PingSummary {
        PingSummary(sent: count, received: count, averageMs: 14.5, lossPercent: 0)
    }
    func deleteAccount(confirmEmail: String, password: String) async throws {}
    func subscribe(peerID: String) async {}
    func unsubscribe(peerID: String) async {}
}

/// The console pages' answers: two-factor, sessions, topology, access rules.
final class MacFixturePages: ConsolePagesAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var method = "none"
    private var ruleState: [String: Bool] = ["r1": true, "r2": true, "r3": false]
    private var ended: Set<String> = []

    func twoFactor() async throws -> TwoFASettings {
        let m = lock.withLock { method }
        return TwoFASettings(enabled: m != "none", currentMethod: m, availableMethods: ["totp", "email"])
    }
    func setupTOTP() async throws -> TOTPSetup {
        TOTPSetup(secret: "JBSWY3DPEHPK3PXPJBSWY3DP",
                  provisioningURL: "otpauth://totp/Wantastic:alex@example.com?secret=JBSWY3DPEHPK3PXPJBSWY3DP&issuer=Wantastic")
    }
    func enableTOTP(secret: String, code: String) async throws {
        guard code == "123456" else { throw ConsoleError.refused("That code is not valid. Check the time on your phone and try the newest code.") }
        lock.withLock { method = "totp" }
    }
    func setTwoFactor(method: String) async throws { lock.withLock { self.method = method } }
    func updateProfile(fullName: String, phone: String) async throws {}
    func changePassword(current: String, new: String) async throws {
        guard current == "fixture-password" else { throw ConsoleError.refused("Current password is incorrect") }
    }
    func sessions() async throws -> [TenantSession] {
        let now = Date()
        let all = [
            TenantSession(id: "s-mac", ipAddress: "203.0.113.4", browser: "Wantastic", os: "macOS", deviceType: "native",
                          lastActivity: now, isCurrent: true),
            TenantSession(id: "s-safari", ipAddress: "198.51.100.20", browser: "Safari", browserVersion: "19", os: "macOS",
                          deviceType: "desktop", lastActivity: now.addingTimeInterval(-3_600 * 5)),
            TenantSession(id: "s-iphone", ipAddress: "192.0.2.77", browser: "Wantastic", os: "iOS", deviceType: "native",
                          lastActivity: now.addingTimeInterval(-86_400)),
            TenantSession(id: "s-unknown", ipAddress: "192.0.2.200", browser: "Unknown", os: "Unknown",
                          lastActivity: now.addingTimeInterval(-86_400 * 3)),
        ]
        let gone = lock.withLock { ended }
        return all.filter { !gone.contains($0.id) }
    }
    func endSession(id: String) async throws { lock.withLock { _ = ended.insert(id) } }
    func topology() async throws -> TopologyGraph {
        let nodes: [TopologyNode] = [
            TopologyNode(id: "server_fixture", label: "Wantastic hub", kind: .server),
            TopologyNode(id: "p-this", label: "Alex's Mac", ip: "10.255.0.12", rxBytes: 80_000_000, txBytes: 20_000_000),
            TopologyNode(id: "p1", label: "nyc-exit", ip: "10.255.0.2", rxBytes: 900_000_000, txBytes: 300_000_000),
            TopologyNode(id: "p2", label: "paris-vps", status: .idle, ip: "10.255.0.3"),
            TopologyNode(id: "p3", label: "home-router", kind: .router, ip: "10.255.0.4", rxBytes: 1_200_000_000,
                         txBytes: 310_000_000, hasSSH: true, hasWinbox: true, groups: ["routers"]),
            TopologyNode(id: "p4", label: "build-server", ip: "10.255.0.5", hasSSH: true, groups: ["servers"]),
            TopologyNode(id: "p5", label: "alex-macbook", ip: "10.255.0.6"),
            TopologyNode(id: "p6", label: "nas", status: .offline, ip: "10.255.0.7", groups: ["servers"]),
            TopologyNode(id: "p7", label: "design-pc", ip: "10.255.0.8"),
            TopologyNode(id: "p8", label: "office-5g", kind: .router, ip: "10.255.0.9", groups: ["routers"]),
            TopologyNode(id: "c1", label: "printer", kind: .knownClient, status: .online),
            TopologyNode(id: "c2", label: "tv", kind: .knownClient, status: .idle),
        ]
        var edges = nodes.filter { $0.kind != .server && $0.kind != .knownClient }
            .map { TopologyEdge(id: "h-" + $0.id, source: "server_fixture", target: $0.id) }
        edges.append(TopologyEdge(id: "d1", source: "p-this", target: "p3", kind: .peerToPeer))
        edges.append(TopologyEdge(id: "d2", source: "p4", target: "p1", kind: .peerToPeer))
        edges.append(TopologyEdge(id: "d3", source: "p5", target: "p4", kind: .peerToPeer, active: false))
        edges.append(TopologyEdge(id: "k1", source: "p3", target: "c1", kind: .other))
        edges.append(TopologyEdge(id: "k2", source: "p3", target: "c2", kind: .other))
        return TopologyGraph(nodes: nodes, edges: edges, generatedAt: Date())
    }
    func aclSettings() async throws -> ACLSettings {
        ACLSettings(enforce: false, canEdit: true, canChangeEnforcement: true)
    }
    func groups() async throws -> [PeerGroup] {
        [PeerGroup(id: "g1", name: "admins", displayName: "Admins", description: "People who manage the network",
                   peerIds: ["p-this", "p5"]),
         PeerGroup(id: "g2", name: "servers", displayName: "Servers", peerIds: ["p4", "p6"]),
         PeerGroup(id: "g3", name: "routers", displayName: "Routers", peerIds: ["p3", "p8"])]
    }
    func rules() async throws -> [AccessRule] {
        let state = lock.withLock { ruleState }
        return [
            AccessRule(id: "r1", name: "Admins manage everything", source: "group:g1", destination: "*", action: "allow",
                       enabled: state["r1"] ?? true),
            AccessRule(id: "r2", name: "Servers reach the NAS", source: "group:g2", destination: "peer:p6", action: "allow",
                       protocols: [6], ports: ["445", "2049"], enabled: state["r2"] ?? true),
            AccessRule(id: "r3", name: "Keep guests off routers", source: "tag:guest", destination: "group:g3", action: "deny",
                       enabled: state["r3"] ?? false),
        ]
    }
    func setRule(id: String, enabled: Bool) async throws { lock.withLock { ruleState[id] = enabled } }
    func checkAccess(from source: String, to destination: String, protocolNumber: Int, port: String) async throws -> AccessCheck {
        if ["p-this", "p5"].contains(source) { return AccessCheck(allowed: true, reason: "rule", matchedRuleName: "Admins manage everything") }
        return AccessCheck(allowed: false, reason: "default_deny")
    }

    // Round 3: the reach matrix and the Account page's extra cards.
    private lazy var matrix: AccessMatrix = {
        let ids = ["p-this", "p1", "p2", "p3", "p4", "p5", "p6", "p7", "p8"]
        let admins: Set<String> = ["p-this", "p5"]
        let allowed = ids.map { from in
            ids.map { to in
                if from == to { return false }
                if admins.contains(from) { return true }
                if ["p4"].contains(from) && to == "p6" { return true }
                if from == "p3" && to == "p8" { return true }
                return to == "p1" && from != "p6"
            }
        }
        return AccessMatrix(peerIDs: ids, allowed: allowed)
    }()
    private var recipients = AlertRecipients(emails: ["noc@example.com", "oncall@example.com"], maxRecipients: 5,
                                             accountEmail: "alex@example.com", canEdit: true)
    private var tokens: [EnrollmentToken] = {
        let now = Date()
        return [
            EnrollmentToken(id: "t1", name: "Branch routers", token: "wnt_enroll_5f2c9a", maxUses: 10, usageCount: 4,
                            expiresAt: now.addingTimeInterval(86_400 * 21), createdAt: now.addingTimeInterval(-86_400 * 9),
                            createdBy: "alex@example.com"),
            EnrollmentToken(id: "t2", name: "Field laptops", token: "wnt_enroll_88e01b", maxUses: 0, usageCount: 12,
                            createdAt: now.addingTimeInterval(-86_400 * 30), createdBy: "alex@example.com"),
            EnrollmentToken(id: "t3", name: "Trade show demo", token: "wnt_enroll_0c77d4", maxUses: 3, usageCount: 3,
                            expiresAt: now.addingTimeInterval(-86_400 * 2), createdAt: now.addingTimeInterval(-86_400 * 12)),
        ]
    }()
    private var keys: [PasskeyInfo] = [
        PasskeyInfo(id: "k1", name: "MacBook Touch ID", createdAt: Date().addingTimeInterval(-86_400 * 60),
                    lastUsedAt: Date().addingTimeInterval(-3_600 * 20), synced: true),
        PasskeyInfo(id: "k2", name: "YubiKey 5C", createdAt: Date().addingTimeInterval(-86_400 * 200)),
    ]

    func accessMatrix(protocolNumber: Int, port: Int) async throws -> AccessMatrix { lock.withLock { matrix } }
    func setPairAccess(from source: String, to destination: String, allow: Bool, protocolNumber: Int,
                       port: Int) async throws -> PairAccessResult {
        try await Task.sleep(for: .milliseconds(250))
        return lock.withLock {
            if let r = matrix.peerIDs.firstIndex(of: source), let c = matrix.peerIDs.firstIndex(of: destination) {
                matrix = matrix.setting(r, c, to: allow)
            }
            return PairAccessResult(allowed: allow, matrix: matrix)
        }
    }
    func updateProfile(fullName: String, phone: String, company: String, language: String) async throws {}
    func alertRecipients() async throws -> AlertRecipients { lock.withLock { recipients } }
    func setAlertRecipients(_ emails: [String]) async throws -> AlertRecipients {
        lock.withLock { recipients.emails = emails; return recipients }
    }
    func enrollmentTokens(tenantID: String) async throws -> [EnrollmentToken] { lock.withLock { tokens } }
    func createEnrollmentToken(tenantID: String, name: String, expiresInDays: Int, maxUses: Int) async throws -> EnrollmentToken {
        let t = EnrollmentToken(id: UUID().uuidString, name: name, token: "wnt_enroll_" + UUID().uuidString.prefix(6).lowercased(),
                                maxUses: maxUses, expiresAt: expiresInDays > 0 ? Date().addingTimeInterval(Double(expiresInDays) * 86_400) : nil,
                                createdAt: Date(), createdBy: "alex@example.com")
        lock.withLock { tokens.insert(t, at: 0) }
        return t
    }
    func deleteEnrollmentToken(tenantID: String, id: String) async throws { lock.withLock { tokens.removeAll { $0.id == id } } }
    func passkeys() async throws -> [PasskeyInfo] { lock.withLock { keys } }
    func renamePasskey(id: String, name: String) async throws {
        lock.withLock { if let i = keys.firstIndex(where: { $0.id == id }) { keys[i].name = name } }
    }
    func deletePasskey(id: String) async throws { lock.withLock { keys.removeAll { $0.id == id } } }
}

/// The device pages' fixture snapshots, shared with the iOS app
/// (ios/App/Support/DeviceFixtures.swift).
typealias MacFixtureDeviceAPI = FixtureDeviceAPI
#endif
