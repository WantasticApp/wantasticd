import Foundation
import Testing
@testable import WantasticConsoleAPI
import WantasticKit

/// Records the calls and answers with canned JSON.
final class RecordingCall: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [(String, String, [String: Any])] = []
    var replies: [String: String] = [:]

    func call(_ service: String, _ method: String, _ json: Data) async throws -> Data {
        let body = (try? JSONSerialization.jsonObject(with: json) as? [String: Any]) ?? [:]
        lock.withLock { calls.append((service, method, body)) }
        return Data((replies[method] ?? "{}").utf8)
    }
}

@Test func twoFactorAndTOTPDecodeLikeTheWebStore() async throws {
    let rec = RecordingCall()
    rec.replies["GetTwoFASettings"] = #"{"enabled":true,"current_method":"totp","available_methods":["totp","email"]}"#
    rec.replies["SetupTOTP"] = #"{"success":true,"totp_secret":"ABCDEFGHIJKLMNOP","totp_provisioning_url":"otpauth://totp/x"}"#
    let api = LiveConsolePagesAPI(call: rec.call)
    let settings = try await api.twoFactor()
    #expect(settings.usesAuthenticatorApp && settings.availableMethods == ["totp", "email"])
    let setup = try await api.setupTOTP()
    #expect(setup.groupedSecret == "ABCD EFGH IJKL MNOP")
    #expect(setup.provisioningURL == "otpauth://totp/x")
    try await api.enableTOTP(secret: setup.secret, code: "123456")
    let last = try #require(rec.calls.last)
    #expect(last.1 == "SetTwoFAMethod")
    #expect(last.2["method"] as? String == "totp" && last.2["totp_code"] as? String == "123456")
    #expect(last.2["totp_secret"] as? String == "ABCDEFGHIJKLMNOP")
}

@Test func refusedActionsThrowTheServersReason() async throws {
    let rec = RecordingCall()
    rec.replies["ChangePassword"] = #"{"success":false,"message":"Current password is incorrect"}"#
    let api = LiveConsolePagesAPI(call: rec.call)
    await #expect(throws: ConsoleError.refused("Current password is incorrect")) {
        try await api.changePassword(current: "a", new: "b")
    }
    // A reply without "success" is not a refusal (DeleteTenantSession on old portals).
    rec.replies["DeleteTenantSession"] = "{}"
    try await api.endSession(id: "s1")
}

@Test func sessionsDecodeTimestampsAndUnknownClients() async throws {
    let rec = RecordingCall()
    rec.replies["ListTenantSessions"] = """
    {"sessions":[{"session_id":"a","ip_address":"1.2.3.4","browser":"Unknown","os":"Unknown","is_current":true,
    "last_activity":{"seconds":1700000000}},{"session_id":"b","browser":"Safari","os":"macOS",
    "last_activity":"2026-12-01T10:00:00Z"}]}
    """
    let sessions = try await LiveConsolePagesAPI(call: rec.call).sessions()
    #expect(sessions.count == 2)
    #expect(sessions[0].clientName == nil && sessions[0].isCurrent)
    #expect(sessions[0].lastActivity == Date(timeIntervalSince1970: 1_700_000_000))
    #expect(sessions[1].clientName == "Safari · macOS")
}

@Test func topologyDecodesProtojsonEnums() async throws {
    let rec = RecordingCall()
    rec.replies["GetTenantTopology"] = """
    {"nodes":[{"id":"server_t","label":"Hub","type":"NODE_TYPE_SERVER","status":"NODE_STATUS_ONLINE"},
    {"id":"p1","label":"Router","type":"NODE_TYPE_ROUTER","status":"NODE_STATUS_IDLE","ip":"10.0.0.2","rx_bytes":"10"},
    {"id":"p2","label":"Mac","type":"NODE_TYPE_PEER","status":"NODE_STATUS_OFFLINE"},
    {"id":"c1","label":"Phone","type":"NODE_TYPE_KNOWN_CLIENT"}],
    "edges":[{"source":"p1","target":"p2","type":"EDGE_TYPE_PEER_TO_PEER","active":true},
    {"id":"e2","source":"server_t","target":"p1","type":"EDGE_TYPE_PEER_TO_SERVER"}]}
    """
    let g = try await LiveConsolePagesAPI(call: rec.call).topology()
    #expect(g.hub?.id == "server_t")
    #expect(g.devices.map(\.id) == ["p1", "p2"])
    #expect(g.devices[0].isUp && !g.devices[1].isUp)
    #expect(g.devices[0].rxBytes == 10)
    #expect(g.knownClients.count == 1)
    #expect(g.directLinks.count == 1 && g.directLinks[0].id == "p1>p2")
    #expect(rec.calls.last?.2["mode"] as? String == "virtual")
}

@Test func accessRulesDescribeSelectors() throws {
    let data = Data(#"""
    {"links":[{"id":"r1","name":"Admins","source_group_id":"group:g1,tag:ops","dest_group_id":"*","action":"allow",
    "protocols":[6],"port_ranges":[{"start":22,"end":22},{"start":8000,"end":8080}],"enabled":true},
    {"id":"r2","action":"deny","source_group_id":"peer:p9","dest_group_id":"group:g1"}]}
    """#.utf8)
    struct List: Decodable { var links: [AccessRule] }
    let rules = try JSONDecoder.console.decode(List.self, from: data).links
    #expect(rules[0].enabled && rules[0].allows)
    #expect(rules[0].protocolText == "TCP 22, 8000–8080")
    #expect(!rules[1].enabled && !rules[1].allows && rules[1].protocolText == nil)
    let groups = [PeerGroup(id: "g1", name: "admins", displayName: "Admins")]
    #expect(AccessRule.describe(rules[0].source, groups: groups, deviceName: { _ in nil }) == ["Admins", "#ops"])
    #expect(AccessRule.describe(rules[1].source, groups: groups, deviceName: { $0 == "p9" ? "Laptop" : nil }) == ["Laptop"])
}

@Test func activityFoldsRepeats() {
    func item(_ id: String, _ t: Double, title: String = "admin@lux", type: String = "ssh") -> DashboardActivity {
        var a = DashboardActivity(id: id, type: type, title: title, subtitle: "1.2.3.4")
        a.timestamp = Date(timeIntervalSince1970: t)
        return a
    }
    let groups = ActivityGroup.group([item("a", 30), item("b", 20), item("c", 25, title: "root@lux"), item("d", 10)])
    #expect(groups.count == 2)
    #expect(groups[0].count == 3 && groups[0].latest == Date(timeIntervalSince1970: 30))
    #expect(groups[1].title == "root@lux")
}

@Test func accountNameReplacesOnlyTheCoreDefault() {
    var info = AccountInfo(fullName: "Karim", email: "k@example.com")
    info.accountName = "Wantastic LLC"
    #expect(AccountDisplayName.isDefault("Account 1") && AccountDisplayName.isDefault("") && !AccountDisplayName.isDefault("Home"))
    #expect(AccountDisplayName.resolve(coreName: "Account 1", console: info, thisMacInConsoleAccount: true) == "Wantastic LLC")
    #expect(AccountDisplayName.resolve(coreName: "Account 1", console: info, thisMacInConsoleAccount: false) == "Account 1")
    #expect(AccountDisplayName.resolve(coreName: "Office", console: info, thisMacInConsoleAccount: true) == "Office")
}

@Test func localSubnetsSkipHostRoutes() {
    var peer = Peer(id: "p", name: "r", publicKey: "k", assignedIp: "10.0.0.2")
    peer.allowedIps = ["10.0.0.2/32", "192.168.88.0/24", "fd00::2/128", "fd00:1::/64"]
    #expect(LocalSubnets.of(peer) == ["192.168.88.0/24", "fd00:1::/64"])
}
