import Foundation
import SwiftUI
import WantasticConsoleAPI
import WantasticKit

/// The console window's strings in one language. The language is the
/// tray's (`TrayStrings.current.language`: WANTASTIC_LANG, then the system
/// list, then English), passed in by the app so tray and window always
/// agree. Templates use named placeholders (`{email}`), as the web console's
/// catalog does; the deletion texts are the web console's, word for word.
public struct ConsoleStrings: Sendable {
    public static let languages = ["en", "fr", "ar", "es", "de"]
    public let language: String
    /// The device the app runs on. Keys that name "this Mac" have iPhone and
    /// iPad variants (`<key>.iphone`, `<key>.ipad`, ConsoleDeviceCatalog.swift);
    /// on the Mac the base key is used.
    public let device: ConsoleDevice

    public init(_ language: String, device: ConsoleDevice = .mac) {
        self.language = Self.languages.contains(language) ? language : "en"
        self.device = device
    }

    public static let english = ConsoleStrings("en")

    public var isRightToLeft: Bool { language == "ar" }
    public var layoutDirection: LayoutDirection { isRightToLeft ? .rightToLeft : .leftToRight }
    public var locale: Locale { Locale(identifier: language) }

    /// The template for key (else English, else the key) with `{name}`
    /// placeholders filled.
    public func callAsFunction(_ key: String, _ values: [String: String] = [:]) -> String {
        var text = deviceVariant(key) ?? consoleCatalog[language]?[key] ?? consoleCatalog["en"]?[key] ?? key
        for (name, value) in values {
            text = text.replacingOccurrences(of: "{\(name)}", with: value)
        }
        return text
    }

    /// The iPhone/iPad wording of key, if it has one (else nil: the base key).
    private func deviceVariant(_ key: String) -> String? {
        guard device != .mac else { return nil }
        let variant = key + "." + device.rawValue
        return consoleDeviceCatalog[language]?[variant] ?? consoleDeviceCatalog["en"]?[variant]
    }

    /// Text that must stay left to right inside Arabic (IP addresses, keys,
    /// emails, numbers with units), wrapped in a left-to-right isolate.
    public func ltr(_ text: String) -> String {
        isRightToLeft ? "\u{2066}" + text + "\u{2069}" : text
    }

    // MARK: Formatting

    public func bytes(_ count: Int64) -> String {
        ltr(count.formatted(.byteCount(style: .binary).locale(locale)))
    }

    public func date(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
    }

    /// "3 min ago", measured from `now`.
    public func relative(_ date: Date, now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    public func percent(_ value: Double) -> String {
        ltr((value / 100).formatted(.percent.precision(.fractionLength(0...1)).locale(locale)))
    }

    public func duration(seconds: Int) -> String {
        let d = Duration.seconds(max(seconds, 1))
        return d.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(locale))
    }

    public func tier(_ tier: AccountTier) -> String {
        switch tier {
        case .free: return self("tier.free")
        case .standard: return self("tier.standard")
        case .premium: return self("tier.premium")
        case .enterprise: return self("tier.enterprise")
        case .unknown: return "—"
        }
    }

    /// A subscription status word ("active", "past_due", …).
    public func subscriptionStatus(_ status: String) -> String {
        let key = "sub." + status.lowercased()
        let text = self(key)
        return text == key ? status : text
    }

    /// "Online", or "Offline 3 h" / "Offline".
    public func presence(online: Bool, lastSeen: Date?, now: Date = Date()) -> String {
        if online { return self("status.online") }
        guard let lastSeen else { return self("status.offline") }
        return self("status.offlineSince", ["time": relative(lastSeen, now: now)])
    }

    /// What to show for a failed call: the console's own text (written for
    /// users), a translated machine code, or ours.
    public func message(for error: Error) -> String {
        switch error {
        case let e as ConsoleError:
            switch e {
            case .refused(let text) where text == ConsoleSessionText.incorrectPassword:
                return self("accountDelete.wrongPassword")
            case .refused(let text) where text == ConsoleSessionText.emailMismatch:
                return self("accountDelete.emailMismatch")
            case .refused(let text):
                return codeText(text) ?? text
            case .rateLimited(_, let wait):
                return self("error.rateLimited", ["time": duration(seconds: wait)])
            case .connectionLost, .notReady, .timedOut:
                return self("error.offline")
            case .badReply:
                return self("error.badReply")
            }
        case is ConsoleHTTPError:
            return self("error.session")
        default:
            return self("error.offline")
        }
    }

    /// Machine codes the console sends for sign-in and reset failures.
    public func codeText(_ code: String) -> String? {
        let key = "code." + code
        let text = self(key)
        return text == key ? nil : text
    }
}

/// The device the console runs on, for the "this Mac" wording.
public enum ConsoleDevice: String, Sendable, CaseIterable {
    case mac, iphone, ipad
}

extension EnvironmentValues {
    @Entry public var consoleStrings = ConsoleStrings.english
}
