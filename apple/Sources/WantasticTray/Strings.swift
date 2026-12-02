import Foundation

// The tray's i18n, ported from pkg/runner/i18n.go: a per-language map of
// format templates (Catalog.swift) and a lookup that formats the active
// language's template, falling back to English, then to the key itself.

/// The languages the tray speaks; English is the base and the fallback.
let supportedLanguages: Set<String> = ["en", "fr", "ar", "es", "de"]
let defaultLanguage = "en"

/// The active language, resolved once: WANTASTIC_LANG first (testing and
/// support), then the user's preferred languages, then English. A GUI app has
/// no POSIX locale, so the system's language list stands in for the Go
/// tray's LC_ALL / LC_MESSAGES / LANG.
let trayLanguage: String = resolveLanguage(
    env: ProcessInfo.processInfo.environment["WANTASTIC_LANG"],
    preferred: Locale.preferredLanguages)

func resolveLanguage(env: String?, preferred: [String]) -> String {
    if let code = normalizeLanguage(env ?? "") { return code }
    for p in preferred {
        if let code = normalizeLanguage(p) { return code }
    }
    return defaultLanguage
}

/// Maps a locale string ("fr-FR", "es_ES.UTF-8", "ar@foo") to a supported
/// primary subtag, or nil if none matches.
func normalizeLanguage(_ s: String) -> String? {
    let lower = s.trimmingCharacters(in: .whitespaces).lowercased()
    let primary = lower.split(whereSeparator: { "-_.@ ".contains($0) }).first.map(String.init) ?? ""
    return supportedLanguages.contains(primary) ? primary : nil
}

/// The tray's strings in one language: `s("key", args...)` is the Go tray's
/// `T(key, args...)`. Derivations take one so tests pin English without
/// touching shared state.
public struct TrayStrings: Sendable {
    public let language: String

    public init(_ language: String) {
        self.language = supportedLanguages.contains(language) ? language : defaultLanguage
    }

    /// The active language's strings.
    public static var current: TrayStrings { TrayStrings(trayLanguage) }
    public static let english = TrayStrings("en")

    public func callAsFunction(_ key: String, _ args: Any...) -> String {
        translate(language, key, args)
    }
}

/// The template for key in lang (else English, else the key itself) with
/// args filled in. With no args the template is returned verbatim, as Go's
/// translate does.
func translate(_ lang: String, _ key: String, _ args: [Any]) -> String {
    guard let template = trayCatalog[lang]?[key] ?? trayCatalog[defaultLanguage]?[key] else { return key }
    if args.isEmpty { return template }
    return goFormat(template, args)
}

/// Fills a Go fmt template: the verbs the catalog uses (%s, %d, %.Nf) and
/// %%. String(format:) cannot stand in: its %s wants a C string and its %d a
/// 32-bit integer.
func goFormat(_ template: String, _ args: [Any]) -> String {
    var out = ""
    var next = 0
    var chars = template.makeIterator()
    while let c = chars.next() {
        guard c == "%" else {
            out.append(c)
            continue
        }
        // Flags, width and precision up to the verb letter.
        var spec = ""
        var verb: Character?
        while let d = chars.next() {
            if d.isLetter || d == "%" {
                verb = d
                break
            }
            spec.append(d)
        }
        guard let verb else {
            out += "%" + spec + "!(NOVERB)"
            break
        }
        if verb == "%" {
            out.append("%")
            continue
        }
        guard next < args.count else {
            out += "%!\(verb)(MISSING)"
            continue
        }
        let arg = args[next]
        next += 1
        switch verb {
        case "d":
            out += integerText(arg)
        case "f":
            let precision = spec.split(separator: ".").last.flatMap { Int($0) } ?? 6
            out += String(format: "%.\(precision)f", doubleValue(arg))
        default:
            out += "\(arg)"
        }
    }
    return out
}

private func integerText(_ arg: Any) -> String {
    switch arg {
    case let v as Int: return String(v)
    case let v as Int64: return String(v)
    case let v as UInt64: return String(v)
    case let v as Int32: return String(v)
    case let v as UInt: return String(v)
    default: return "\(arg)"
    }
}

private func doubleValue(_ arg: Any) -> Double {
    switch arg {
    case let v as Double: return v
    case let v as Float: return Double(v)
    case let v as Int: return Double(v)
    case let v as Int64: return Double(v)
    default: return 0
    }
}
