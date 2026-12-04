import Foundation
import Testing
@testable import WantasticConsole

/// The iPhone/iPad wording of the "this Mac" keys (ios/APP_PLAN.md 10.2).
@Suite struct ConsoleDeviceCatalogTests {
    @Test func everyVariantInEveryLanguage() throws {
        #expect(Set(consoleDeviceCatalog.keys) == ["en", "fr", "ar", "es", "de"])
        for (lang, table) in consoleDeviceCatalog {
            for key in consoleDeviceKeys {
                for device in [ConsoleDevice.iphone, .ipad] {
                    let text = try #require(table[key + "." + device.rawValue], "\(lang) \(key).\(device)")
                    #expect(!text.contains("Mac") && !text.contains("DEVICE"), "\(lang) \(key)")
                    #expect(text.contains(device == .iphone ? "iPhone" : "iPad"), "\(lang) \(key)")
                    let base = try #require(consoleCatalog[lang]?[key], "\(lang) \(key) base")
                    #expect(placeholders(text) == placeholders(base), "\(lang) \(key) placeholders")
                }
            }
        }
    }

    @Test func theMacKeepsItsWordingAndPhonesGetTheirs() {
        #expect(ConsoleStrings("en")("overview.thisMac") == "This Mac")
        #expect(ConsoleStrings("en", device: .iphone)("overview.thisMac") == "This iPhone")
        #expect(ConsoleStrings("fr", device: .ipad)("overview.thisMacShow") == "Afficher cet iPad")
        #expect(ConsoleStrings("de", device: .iphone)("devices.removeThisMacTitle", ["name": "x"]) == "Dieses iPhone (x) entfernen?")
        // Keys without a variant are the base text on every device.
        #expect(ConsoleStrings("en", device: .iphone)("nav.devices") == ConsoleStrings("en")("nav.devices"))
    }

    private func placeholders(_ text: String) -> Set<String> {
        Set(text.matches(of: /\{([a-z0-9]+)\}/).map { String($0.output.1) })
    }
}
