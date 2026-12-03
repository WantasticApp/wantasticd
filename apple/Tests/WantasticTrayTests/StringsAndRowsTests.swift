import Foundation
import Testing
import WantasticControl
@testable import WantasticTray

// The catalog port (the checks of pkg/runner/i18n_test.go) and the pure rows
// of local access, accounts and the notice.
private let en = TrayStrings.english

@Test func everyKeyTranslatedAndNoExtras() throws {
    let base = try #require(trayCatalog["en"])
    #expect(Set(trayCatalog.keys) == supportedLanguages)
    for lang in supportedLanguages where lang != "en" {
        let other = try #require(trayCatalog[lang])
        #expect(Set(other.keys) == Set(base.keys), "language \(lang)")
    }
}

/// The verb letters of a template, with "%%" removed first.
private func verbs(_ template: String) -> [Character] {
    let t = template.replacingOccurrences(of: "%%", with: "")
    var out: [Character] = []
    var inVerb = false
    for c in t {
        if c == "%" { inVerb = true; continue }
        if inVerb && c.isLetter { out.append(c); inVerb = false }
    }
    return out.sorted()
}

@Test func verbConsistency() throws {
    let base = try #require(trayCatalog["en"])
    for lang in supportedLanguages where lang != "en" {
        for (key, template) in trayCatalog[lang] ?? [:] {
            #expect(verbs(template) == verbs(base[key] ?? ""), "\(lang) \(key)")
        }
    }
}

@Test func fallbackAndFormatting() {
    #expect(translate("zz", "menu.quit", []) == "Quit")
    #expect(translate("en", "no.such.key", []) == "no.such.key")
    #expect(translate("fr", "no.such.key", []) == "no.such.key")
    #expect(TrayStrings("zz").language == "en")
    // Go fmt verbs: strings, 64-bit integers and fixed-point floats.
    #expect(en("peers", 3, 12) == "Peers: 3 direct, 12 relay")
    #expect(en("ping.summary", 2, 3, 150.4) == "Ping: 2/3 peers answered · avg 150 ms")
    #expect(en("error.daemon.http", 500, "boom") == "daemon: HTTP 500: boom")
    #expect(goFormat("%d%% of %s", [Int64(5), "x"]) == "5% of x")
    #expect(goFormat("%s and %s", ["a"]) == "a and %!s(MISSING)")
    #expect(TrayStrings("fr")("menu.quit") != "Quit")
}

@Test func languageResolution() {
    #expect(resolveLanguage(env: "de_DE.UTF-8", preferred: ["fr-FR"]) == "de")
    #expect(resolveLanguage(env: nil, preferred: ["ja-JP", "es-419"]) == "es")
    #expect(resolveLanguage(env: "", preferred: ["ar"]) == "ar")
    #expect(resolveLanguage(env: nil, preferred: ["ja"]) == "en")
    #expect(normalizeLanguage("ar@foo") == "ar")
}

@Test func localAccessRow() {
    let st = StatusResponse(running: true, localAccess: true)
    var row = deriveLocalAccess(st, on: false, pending: "", en)
    #expect(row.checked && row.enabled && row.title == "Share this device's local network")
    // While a change runs the switch keeps what the user asked for.
    row = deriveLocalAccess(st, on: false, pending: en("local.pending.off"), en)
    #expect(!row.checked && row.title == "Share this device's local network · turning off…")
    row = deriveLocalAccess(nil, on: true, pending: "", en)
    #expect(!row.enabled && row.checked && row.tooltip == "Daemon not running")
    row = deriveLocalAccess(StatusResponse(running: true, claim: ClaimStatus(url: "u")), on: false, pending: "", en)
    #expect(!row.enabled && row.tooltip == "Log in first")
    // Tunnel down: no core to change it; the switch shows the last setting.
    row = deriveLocalAccess(st, on: false, pending: "", tunnelRunning: false, en)
    #expect(!row.enabled && row.checked && row.tooltip == "Connect first")
}

@Test func accountMenu() {
    let one = [Account(id: "a", name: "Home", active: true)]
    var m = deriveAccountMenu(one, pending: [:], armed: [], claimURL: "", en)
    #expect(m.header == "Account: Home" && m.singleShown && m.rows.isEmpty)

    let list = [
        Account(id: "a", name: "Home", active: true, address: "10.0.0.2"),
        Account(id: "b", name: "Work", address: "10.1.0.2"),
        Account(id: "c", name: "New", pending: true, claimURL: "https://wantastic.app/claim?key=c"),
    ]
    m = deriveAccountMenu(list, pending: [:], armed: [], claimURL: "https://wantastic.app/claim?key=c", en)
    #expect(!m.singleShown && m.claimURL == "https://wantastic.app/claim?key=c")
    #expect(m.rows.map(\.title) == ["Home · 10.0.0.2", "Work · 10.1.0.2", "New · waiting for claim"])
    #expect(m.rows.map(\.trash) == [.hidden, .shown, .shown])
    #expect(m.rows[0].checked && m.rows[2].tooltip == "Click to show its claim code again")

    m = deriveAccountMenu(list, pending: ["b": "switching…"], armed: ["c"], claimURL: "x", en)
    #expect(m.rows[1].title == "Work · switching…" && m.rows[1].trash == .hidden)
    #expect(m.rows[2].title == "New · click the bin again to remove" && m.rows[2].trash == .armed)
    // The QR goes once its account is claimed.
    #expect(m.claimURL == "")
}

@Test func noticeShowsRecentErrorsOnly() {
    let t0 = Date(timeIntervalSince1970: 1000)
    var n = TrayNotice()
    n.report(okText: "Connected", notice: "", error: nil, now: t0)
    #expect(n.text == "✓ Connected" && n.errorText(now: t0) == "")
    n.report(okText: "Connected", notice: "", error: String(repeating: "x", count: 80), now: t0)
    #expect(n.errorText(now: t0.addingTimeInterval(1)).count == TrayNotice.maxLength)
    #expect(n.errorText(now: t0.addingTimeInterval(TrayNotice.ttl + 1)) == "")
}

@Test func publicIPTrace() {
    #expect(readTrayPublicIP("fl=1\nh=x\nip=203.0.113.7\nts=1") == "203.0.113.7")
    #expect(readTrayPublicIP("ip=10.0.0.1\n") == nil)
    #expect(readTrayPublicIP("ip=2001:db8::1\n") == nil)
    #expect(readTrayPublicIP("h=x\n") == nil)
    let a = TrayEgressKey(StatusResponse(pubKey: "k", tunnelStartedAt: 1))
    var st = StatusResponse(pubKey: "k", tunnelStartedAt: 1)
    st.exitNodeState = ExitNodeStatus(using: ExitUse(ip: "10.0.0.9", state: "active", since: 5))
    #expect(a != TrayEgressKey(st))
}

@Test func endpointHosts() {
    #expect(endpointHost("1.2.3.4:51820") == "1.2.3.4")
    #expect(endpointHost("[2001:db8::1]:51820") == "2001:db8::1")
    #expect(endpointHost("[::ffff:1.2.3.4]:5") == "1.2.3.4")
    #expect(endpointHost("") == "")
    #expect(trayDuration(59.6) == "1m00s" && trayDuration(90_000) == "1d01h")
}

@Test func diagnosticsFallbackSaysWhyAndWhat() throws {
    let text = trayDiagnosticsFallback(appVersion: "1.0.0", tunnel: "disconnected", error: "The tunnel is not running",
                                       now: Date(timeIntervalSince1970: 1_800_000_000))
    let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    #expect(object["ok"] as? Bool == false && object["source"] as? String == "app")
    #expect(object["app_version"] as? String == "1.0.0" && object["tunnel"] as? String == "disconnected")
    #expect(object["error"] as? String == "The tunnel is not running")
    #expect(object["generated_at"] as? String == "2027-01-15T08:00:00Z")
}
