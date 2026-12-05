import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WantasticConsole
@testable import WantasticConsoleAPI
import WantasticKit

/// Every key in all five languages, the same placeholders, translated
/// (except brand and protocol names), and the deletion texts word for word
/// the web console's.
@Suite struct ConsoleCatalogTests {
    private static let untranslated: Set<String> = [
        "window.title", "detail.winbox", "detail.ping", "twofa.sms", "twofa.whatsapp", "overview.trafficValue",
        "tier.standard", "tier.premium", "status.online", "status.offline", "status.offlineSince", "devices.col.name",
        "devices.name", "account.name", "devices.col.status", "billing.status", "signin.code.field", "detail.client",
        "twofa.passkey", "tier.enterprise", "overview.plan", "account.plan", "billing.plan", "nav.devices", "detail.notes",
        "devices.col.tags", "detail.vpnIP", "devices.col.ip", "detail.os", "devices.col.os", "conn.offline",
        "sub.active",
    ]

    private static func placeholders(_ text: String) -> Set<String> {
        Set(text.matches(of: /\{([a-z0-9]+)\}/).map { String($0.output.1) })
    }

    @Test func exactlyTheTraysLanguages() {
        #expect(Set(consoleCatalog.keys) == ["en", "fr", "ar", "es", "de"])
        #expect(ConsoleStrings.languages == ["en", "fr", "ar", "es", "de"])
        #expect(ConsoleStrings("pt").language == "en")
    }

    @Test(arguments: ["fr", "ar", "es", "de"])
    func everyKeyInEveryLanguage(_ lang: String) throws {
        let en = try #require(consoleCatalog["en"])
        let other = try #require(consoleCatalog[lang])
        #expect(Set(other.keys) == Set(en.keys), "\(lang): missing \(Set(en.keys).subtracting(other.keys)), extra \(Set(other.keys).subtracting(en.keys))")
        for (key, text) in en {
            let translated = other[key] ?? ""
            #expect(!translated.isEmpty, "\(lang) \(key)")
            #expect(Self.placeholders(translated) == Self.placeholders(text), "\(lang) \(key) placeholders")
            if lang != "en" && translated == text && !Self.untranslated.contains(key) {
                Issue.record("\(lang) \(key) is untranslated")
            }
        }
    }

    @Test func arabicIsFullyTranslated() throws {
        let en = try #require(consoleCatalog["en"])
        let ar = try #require(consoleCatalog["ar"])
        let same = en.keys.filter { ar[$0] == en[$0] && !Self.untranslated.contains($0) }
        #expect(same.isEmpty, "untranslated in ar: \(same.sorted())")
    }

    /// The web console's deletion text (console/src/lib/accountDeletionI18n.ts).
    @Test func deletionTextIsTheWebConsoles() {
        let en = ConsoleStrings.english
        #expect(en("ui.accountDelete.dialogNote", ["email": "a@b.c"]) == "This permanently deletes a@b.c. It cannot be undone or recovered.")
        #expect(en("ui.accountDelete.confirm") == "Delete account permanently")
        #expect(en("ui.accountDelete.cancel") == "Keep my account")
        #expect(ConsoleStrings("fr")("ui.accountDelete.cancel") == "Conserver mon compte")
        #expect(ConsoleStrings("ar")("ui.accountDelete.confirm") == "حذف الحساب نهائيًا")
        #expect(ConsoleStrings("de")("ui.accountDelete.typeEmail", ["email": "x"]) == "Geben Sie zur Bestätigung x ein")
    }

    @Test func arabicRunsRightToLeftWithLeftToRightValues() {
        let ar = ConsoleStrings("ar")
        #expect(ar.isRightToLeft && ar.layoutDirection == .rightToLeft)
        #expect(ar.ltr("10.0.0.2") == "\u{2066}10.0.0.2\u{2069}")
        #expect(ConsoleStrings.english.ltr("10.0.0.2") == "10.0.0.2")
        #expect(ConsoleStrings("fr").layoutDirection == .leftToRight)
    }

    @Test func errorsAreTranslated() {
        let fr = ConsoleStrings("fr")
        #expect(fr.message(for: ConsoleError.refused("INVALID_CREDENTIALS")) == "E-mail ou mot de passe incorrect.")
        #expect(fr.message(for: ConsoleError.refused("Access denied.")) == "Access denied.")
        #expect(fr.message(for: ConsoleError.connectionLost).hasPrefix("Pas de connexion"))
        #expect(ConsoleStrings.english.presence(online: true, lastSeen: nil) == "Online")
        #expect(ConsoleStrings.english.subscriptionStatus("past_due") == "Payment due")
        #expect(ConsoleStrings.english.subscriptionStatus("weird") == "weird")
    }

    @MainActor
    @Test(arguments: ["en", "ar"])
    func sidebarRendersInBothDirections(_ lang: String) throws {
        _ = NSApplication.shared
        let strings = ConsoleStrings(lang)
        let h = Harness()
        let view = ConsoleSplitView(session: h.session)
            .environment(\.consoleStrings, strings)
            .environment(\.layoutDirection, strings.layoutDirection)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width > 0)
        for section in ConsoleSection.allCases {
            #expect(strings(section.titleKey) != section.titleKey)
        }
    }

    @Test func everySectionHasAWebPage() {
        // No Billing section (owner decision): Account has the plan button.
        #expect(ConsoleSection.allCases.count == 7)
        #expect(ConsoleSection.allCases.filter(\.isNative) == [.overview, .devices, .account])
        #expect(ConsoleSection.access.webPage == .access)
    }

    /// No in-app purchase exists and no section page leads to checkout;
    /// the one way to plans is Account's button to the web billing page
    /// (owner decision 2026-12-05: web checkout everywhere), and the app
    /// never mentions an App Store subscription.
    @Test func billingNeverLinksToAPurchasePage() {
        #expect(WebPage.billing.path == "/billing")
        for section in ConsoleSection.allCases {
            #expect(section.webPage?.path.contains("billing") != true)
        }
        for language in ["en", "fr", "ar", "es", "de"] {
            let s = ConsoleStrings(language)
            #expect(s("ui.accountDelete.appStore") == "ui.accountDelete.appStore")
            // No "create an account" link: the web sign-up page sells plans.
            #expect(s("signin.create") == "signin.create")
        }
    }
}


/// Every error, blocked or attention state offers "Get help": the docs link
/// and its title in all five languages (the console's catalog; the app's is
/// checked in HomeDashboardTests).
@Suite struct GetHelpTests {
    @Test func opensTheDocs() {
        #expect(WTHelp.docsURL.absoluteString == "https://wantastic.app/docs")
        #expect(WTHelp.docsURL.scheme == "https")
    }

    @Test func titleInEveryLanguage() {
        let titles = ConsoleStrings.languages.map { ConsoleStrings($0)("common.getHelp") }
        #expect(titles.count == 5)
        #expect(titles.allSatisfy { !$0.isEmpty && $0 != "common.getHelp" })
        #expect(ConsoleStrings("en")("common.getHelp") == "Get help")
        // Translated, not the English fallback.
        #expect(Set(titles).count == 5)
    }
}
