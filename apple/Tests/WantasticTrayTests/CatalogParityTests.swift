import AppKit
import Foundation
import Testing
@testable import WantasticTray

// The rest of pkg/runner/i18n_test.go (TestFormattedRenders,
// TestNormalizeLang) and a check that the port keeps the Go tray's wording:
// every key of pkg/runner/i18n.go is here with the same text in all five
// languages.

@Test func exactlyTheGoTraysLanguages() {
    #expect(supportedLanguages == ["en", "fr", "ar", "es", "de"])
    #expect(defaultLanguage == "en")
}

@Test(arguments: ["en", "fr", "ar", "es", "de"])
func formattedRenders(_ lang: String) {
    let peers = translate(lang, "peers", [Int64(3), Int64(2)])
    #expect(peers.contains("3") && peers.contains("2"), "peers[\(lang)] = \(peers)")
    #expect(translate(lang, "exit.use.ok", ["10.0.0.5"]).contains("10.0.0.5"))
    #expect(!translate(lang, "ping.summary", [Int64(2), Int64(3), 12.0]).contains("%!"))
    #expect(translate(lang, "version", ["1.2.3"]).contains("1.2.3"))
}

@Test func normalizeLanguageTable() {
    let cases: [(String, String?)] = [
        ("en", "en"), ("en-US", "en"), ("fr_FR.UTF-8", "fr"), ("es-ES", "es"), ("de", "de"),
        ("ar-EG", "ar"), ("AR", "ar"),
        ("pt-BR", nil), ("C", nil), ("POSIX", nil), ("", nil), ("zh_CN.GB18030", nil),
    ]
    for (input, want) in cases {
        #expect(normalizeLanguage(input) == want, "normalizeLanguage(\(input))")
    }
    // An unsupported override falls through to the preferred languages.
    #expect(resolveLanguage(env: "pt", preferred: ["de-AT"]) == "de")
}

/// The Go tray's catalog, read from pkg/runner/i18n.go in this repository:
/// `"xx": {` opens a language, `"key": "text",` lines fill it.
private func goCatalog() throws -> [String: [String: String]] {
    let path = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // WantasticTrayTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // apple
        .deletingLastPathComponent() // repository root
        .appendingPathComponent("pkg/runner/i18n.go")
    let source = try String(contentsOf: path, encoding: .utf8)
    let lang = try Regex(#"^\t"([a-z]{2})": \{$"#)
    let entry = try Regex(#"^\t\t"([^"]+)":\s+"((?:[^"\\]|\\.)*)",$"#)
    var out: [String: [String: String]] = [:]
    var current: String?
    for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
        if let m = line.wholeMatch(of: lang) {
            current = String(m.output[1].substring ?? "")
            out[current!] = [:]
        } else if let cur = current, let m = line.wholeMatch(of: entry) {
            let key = String(m.output[1].substring ?? "")
            // A Go interpreted string literal with these escapes is a JSON string.
            let literal = "\"" + String(m.output[2].substring ?? "") + "\""
            out[cur]?[key] = try JSONDecoder().decode(String.self, from: Data(literal.utf8))
        }
    }
    return out
}

@Test func sameWordingAsTheGoTray() throws {
    let go = try goCatalog()
    #expect(Set(go.keys) == supportedLanguages)
    // Guards the parser: the Go catalog has well over a hundred keys.
    #expect((go["en"]?.count ?? 0) > 100)
    for (lang, goStrings) in go {
        let swift = try #require(trayCatalog[lang], "language \(lang)")
        for (key, text) in goStrings {
            #expect(swift[key] == text, "\(lang) \(key)")
        }
        // Keys only the port has: the extension-specific rows, the signed-out
        // sign-in card and the data declaration window.
        #expect(Set(swift.keys).subtracting(goStrings.keys)
                    == Set(["details.allow.vpn", "exit.connect.first"] + signInCardKeys + consentKeys + diagnosticsKeys
                           + firewallKeys + nativeConsoleKeys + aboutLegalKeys + helpKeys),
                "language \(lang)")
    }
}

/// "Open Wantastic…": the native console window (macOS app only).
private let nativeConsoleKeys = ["console.native", "console.native.tooltip"]

@Test(arguments: ["en", "fr", "ar", "es", "de"])
func nativeConsoleItemIsTranslated(_ lang: String) {
    for key in nativeConsoleKeys {
        let text = trayCatalog[lang]?[key] ?? ""
        #expect(!text.isEmpty, "\(lang) \(key)")
        #expect(lang == "en" || text != trayCatalog["en"]?[key], "\(lang) \(key) is untranslated")
    }
}

/// More → Copy diagnostics (the Go tray has a log file to open instead).
private let diagnosticsKeys = ["diag.copy", "diag.copy.tooltip", "diag.collecting", "diag.done"]

@Test(arguments: ["en", "fr", "ar", "es", "de"])
func diagnosticsAreTranslated(_ lang: String) {
    for key in diagnosticsKeys {
        let text = trayCatalog[lang]?[key] ?? ""
        #expect(!text.isEmpty, "\(lang) \(key)")
        #expect(lang == "en" || text != trayCatalog["en"]?[key], "\(lang) \(key) is untranslated")
    }
}

/// More → the firewall stealth-mode notice (macOS app only).
private let firewallKeys = ["firewall.stealth", "firewall.stealth.tooltip"]

@Test(arguments: ["en", "fr", "ar", "es", "de"])
func firewallNoticeIsTranslated(_ lang: String) {
    for key in firewallKeys {
        let text = trayCatalog[lang]?[key] ?? ""
        #expect(!text.isEmpty, "\(lang) \(key)")
        #expect(lang == "en" || text != trayCatalog["en"]?[key], "\(lang) \(key) is untranslated")
    }
}

/// The signed-out menu's sign-in card (the Go tray has none).
private let signInCardKeys = ["login.card.title", "login.card.subtitle"]

@Test(arguments: ["en", "fr", "ar", "es", "de"])
func signInCardIsTranslated(_ lang: String) {
    for key in signInCardKeys {
        let text = trayCatalog[lang]?[key] ?? ""
        #expect(!text.isEmpty, "\(lang) \(key)")
        #expect(lang == "en" || text != trayCatalog["en"]?[key], "\(lang) \(key) is untranslated")
    }
}

private let consentKeys = [
    "consent.title", "consent.collect.lead", "consent.collect", "consent.traffic.lead", "consent.traffic",
    "consent.use.lead", "consent.use", "consent.policy", "consent.continue", "consent.close",
    "consent.translation", "consent.menu",
]

@Test(arguments: ["en", "fr", "ar", "es", "de"])
func dataDeclarationIsComplete(_ lang: String) {
    // Every string of the declaration is there; only English has no
    // "this is a translation" footer.
    for key in consentKeys where key != "consent.translation" {
        let text = trayCatalog[lang]?[key] ?? ""
        #expect(!text.isEmpty, "\(lang) \(key)")
    }
    let footer = trayCatalog[lang]?["consent.translation"]
    #expect(footer?.isEmpty == (lang == "en"))
    #expect(DataDeclaration.paragraphs(TrayStrings(lang)).count == 3)
    // Guideline 5.4's wording, and no Ask AI (not in the Mac app).
    #expect(trayCatalog[lang]?["consent.askai"] == nil, "\(lang)")
    let all = DataDeclaration.paragraphs(TrayStrings(lang)).map { $0.lead + " " + $0.text }.joined(separator: " ")
    #expect(!all.contains("Ask AI"), "\(lang)")
    #expect(all.contains("DNS"), "\(lang): the DNS sentence is missing")
    // The device details name the MAC addresses the extension sends
    // (internal/wusp/platforms desktop_darwin.go, inProcess).
    #expect(trayCatalog[lang]?["consent.collect"]?.contains("MAC") == true, "\(lang): MAC addresses not declared")
    if lang == "en" {
        #expect(all.contains("While you use an exit node, all your DNS lookups go through the tunnel"))
        #expect(all.contains("We do not sell, use, or disclose to third parties any data for any purpose."))
    }
}

/// About › Privacy Policy, Terms of Service and Delete account… (guideline
/// 5.1.1(i) and (v)).
private let aboutLegalKeys = [
    "about.privacy", "about.privacy.tooltip", "about.terms", "about.terms.tooltip",
    "about.delete", "about.delete.tooltip",
]

@Test(arguments: ["en", "fr", "ar", "es", "de"])
func aboutLegalItemsAreTranslated(_ lang: String) {
    for key in aboutLegalKeys {
        let text = trayCatalog[lang]?[key] ?? ""
        #expect(!text.isEmpty, "\(lang) \(key)")
        if !key.hasSuffix(".tooltip") {
            #expect(lang == "en" || text != trayCatalog["en"]?[key], "\(lang) \(key) is untranslated")
        }
    }
    #expect(trayCatalog[lang]?["about.delete"]?.hasSuffix("…") == true, "\(lang): opens a page, so it ends in …")
}

@Test func dataDeclarationAcceptanceIsVersioned() throws {
    let suite = "wantastic.test.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(!DataDeclaration.isAccepted(defaults))
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    DataDeclaration.recordAcceptance(defaults, now: now)
    #expect(DataDeclaration.isAccepted(defaults))
    #expect(defaults.object(forKey: DataDeclaration.acceptedAtKey) as? Date == now)
    // An older version accepted: shown again.
    defaults.set(DataDeclaration.currentVersion - 1, forKey: DataDeclaration.acceptedVersionKey)
    #expect(!DataDeclaration.isAccepted(defaults))
}

@MainActor
@Test(arguments: ["en", "fr", "ar", "es", "de"])
func dataDeclarationFitsWithoutScrolling(_ lang: String) throws {
    // Spec: all of the text shows at the default size in every language,
    // German and French being the longest; the window is sized to it.
    _ = NSApplication.shared
    let window = DataDeclarationWindow(mode: .firstUse, strings: TrayStrings(lang)).makeWindow()
    let content = try #require(window.contentView)
    let height = content.fittingSize.height
    #expect(height > 300 && height < 900, "\(lang): \(height)")
    #expect(window.contentLayoutRect.height >= height - 1, "\(lang)")
    #expect(content.userInterfaceLayoutDirection == (lang == "ar" ? .rightToLeft : .leftToRight))
}

/// "Get help" in the menu (owner rule: every surface links to the docs).
let helpKeys = ["help.get", "help.tooltip"]
