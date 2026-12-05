import Foundation
import Testing
import WantasticAppModel
import WantasticConsoleAPI
@testable import WantasticMacUI

@Test(arguments: ["fr", "ar", "es", "de"])
func macStringsAreComplete(_ lang: String) throws {
    let en = try #require(macCatalog["en"])
    let other = try #require(macCatalog[lang])
    let missing = Set(en.keys).subtracting(other.keys).sorted()
    #expect(missing.isEmpty, "\(lang) misses \(missing)")
    for (key, value) in en {
        let placeholders = Set(value.matches(of: /\{[a-z]+\}/).map { String($0.output) })
        let translated = Set((other[key] ?? "").matches(of: /\{[a-z]+\}/).map { String($0.output) })
        #expect(placeholders == translated, "\(lang) \(key)")
    }
}

@Test func unknownLanguageFallsBackToEnglish() {
    #expect(MacStrings("xx").language == "en")
    #expect(MacStrings("ar").isRightToLeft)
}

@Test func homeStringsUseMacGrammar() {
    // iOS templates written for "iPhone" read naturally for "Mac".
    #expect(!IOSStrings("fr", device: "Mac")("home.offer").contains("cet Mac"))
    #expect(IOSStrings("fr", device: "Mac")("home.offer").contains("ce Mac"))
    #expect(!IOSStrings("de", device: "Mac")("home.offer").lowercased().contains("dieses mac "))
    #expect(IOSStrings("en", device: "Mac")("home.offer") == "Allow this Mac as exit node")
}

@Test func sidebarItemsAreAllNativeAndNoBilling() {
    #expect(SidebarItem.numbered == SidebarItem.allCases)
    #expect(SidebarItem(rawValue: "billing") == nil)
    #expect(SidebarItem.allCases.allSatisfy { !MacStrings("en")($0.titleKey).hasPrefix("sidebar.") })
}

@Test(arguments: ["fr", "ar", "es", "de"])
func macPagesStringsAreComplete(_ lang: String) throws {
    let en = try #require(macPagesCatalog["en"])
    let other = try #require(macPagesCatalog[lang])
    let missing = Set(en.keys).subtracting(other.keys).sorted()
    #expect(missing.isEmpty, "\(lang) misses \(missing)")
    for (key, value) in en {
        let placeholders = Set(value.matches(of: /\{[a-z]+\}/).map { String($0.output) })
        let translated = Set((other[key] ?? "").matches(of: /\{[a-z]+\}/).map { String($0.output) })
        #expect(placeholders == translated, "\(lang) \(key)")
        // Owner rule: no all-caps labels.
        let text = other[key] ?? ""
        let cased = text.filter { $0.isUppercase || $0.isLowercase }
        let shouting = cased.count >= 5 && cased.allSatisfy(\.isUppercase)
        #expect(!shouting, "\(lang) \(key)")
    }
}

@Test func activitySentencesReadAsSentences() {
    let m = MacStrings("en")
    let ssh = ActivityGroup(id: "1", type: "ssh", title: "admin@lux-hex", subtitle: "10.0.0.5", peerName: "lux-hex",
                            count: 3, latest: nil, active: false)
    #expect(ActivitySentence.make(ssh, m).sentence == "admin opened SSH on lux-hex")
    #expect(ActivitySentence.make(ssh, m).detail == "10.0.0.5")
    let winbox = ActivityGroup(id: "2", type: "winbox", title: "lux-hex Winbox · lux-hex", subtitle: "admin",
                               peerName: "lux-hex", count: 7, latest: nil, active: false)
    #expect(ActivitySentence.make(winbox, m).sentence == "admin opened Winbox on lux-hex")
    let login = ActivityGroup(id: "3", type: "login", title: "Unknown · Unknown", subtitle: "Unknown", peerName: "",
                              count: 1, latest: nil, active: false)
    #expect(ActivitySentence.make(login, m).sentence == "Signed in from an unrecognised browser")
    #expect(ActivitySentence.make(login, m).detail == nil)
}

// Round 3: the device tab strip shows what fits and keeps More at the
// trailing edge instead of scrolling tabs out of sight.
@Test func tabStripFitsChipsAndKeepsMore() {
    let widths: [CGFloat] = [100, 90, 80, 120, 110, 95]
    let total = widths.reduce(0, +) + 6 * 5
    #expect(TabStrip.visibleCount(widths: widths, available: total, moreWidth: 90, spacing: 6) == 6)
    // 90 (More) + 6 + 100 + 6 + 90 + 6 + 80 = 378 fits 400; adding 120 does not.
    #expect(TabStrip.visibleCount(widths: widths, available: 400, moreWidth: 90, spacing: 6) == 3)
    #expect(TabStrip.visibleCount(widths: widths, available: 50, moreWidth: 90, spacing: 6) == 1)
    #expect(TabStrip.visibleCount(widths: widths, available: 0, moreWidth: 90, spacing: 6) == 6)
}
