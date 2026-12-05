import Foundation
import WantasticTray

/// The iPhone/iPad app's own text (IOSCatalog.swift) in the tray's five
/// languages. Templates use named placeholders (`{name}`); `{device}` is
/// always filled with "iPhone" or "iPad". A key the iOS catalog does not
/// have falls back to the tray's catalog (same words as the Mac), then to
/// the key itself.
public struct IOSStrings: Sendable {
    public let language: String
    /// "iPhone" or "iPad" (never translated).
    public let device: String

    public init(_ language: String = TrayStrings.current.language, device: String = "iPhone") {
        self.language = iosCatalog[language] == nil ? "en" : language
        self.device = device
    }

    public static let english = IOSStrings("en")

    /// The Mac window reuses these strings with `device` "Mac": French and
    /// German templates written for "iPhone"/"iPad" (neuter, vowel-initial)
    /// take the masculine forms for "Mac".
    static func macGrammar(_ text: String, language: String) -> String {
        switch language {
        case "fr":
            return text.replacingOccurrences(of: "cet Mac", with: "ce Mac")
                .replacingOccurrences(of: "Cet Mac", with: "Ce Mac")
        case "de":
            return text.replacingOccurrences(of: "Dieses Mac ", with: "Dieser Mac ")
                .replacingOccurrences(of: "dieses Mac ", with: "diesen Mac ")
        default:
            return text
        }
    }

    /// The tray's strings in the same language (status lines, consent text).
    public var tray: TrayStrings { TrayStrings(language) }

    public var isRightToLeft: Bool { language == "ar" }

    public func callAsFunction(_ key: String, _ values: [String: String] = [:]) -> String {
        var text = iosCatalog[language]?[key] ?? iosCatalog["en"]?[key] ?? tray(key)
        text = text.replacingOccurrences(of: "{device}", with: device)
        if device == "Mac" { text = Self.macGrammar(text, language: language) }
        for (name, value) in values {
            text = text.replacingOccurrences(of: "{\(name)}", with: value)
        }
        return text
    }

    /// Text that must stay left to right inside Arabic (IPs, keys, units),
    /// in a left-to-right isolate.
    public func ltr(_ text: String) -> String {
        isRightToLeft ? "\u{2066}" + text + "\u{2069}" : text
    }

    /// Text as it may leave the app (clipboard, share): without the bidi
    /// controls `ltr` adds for display (U+2066–U+2069) or LRM/RLM/ALM
    /// (U+200E, U+200F, U+061C) and the embedding controls (U+202A–U+202E). An IP
    /// pasted into ssh or a browser with them fails or goes elsewhere.
    public static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isBidiControl($0) }))
    }

    static func isBidiControl(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }

    /// "12 ms" for a round trip.
    public func milliseconds(_ ms: Double) -> String {
        ltr(self("unit.ms", ["value": String(format: "%.0f", ms)]))
    }

    /// Bytes as "1.2 MB" in the app's language.
    public func bytes(_ count: UInt64) -> String {
        ltr(Int64(clamping: count).formatted(.byteCount(style: .binary).locale(Locale(identifier: language))))
    }

    /// "2 min ago" in the app's language (`narrow`: the shortest form, for
    /// a row's second line).
    public func relative(_ date: Date, now: Date = Date(), narrow: Bool = false) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: language)
        formatter.unitsStyle = narrow ? .abbreviated : .short
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
