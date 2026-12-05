import Foundation

/// WireGuard public keys reach the app in two spellings: the console and the
/// core's own `pubkey` use base64, while the core's peer list (read from
/// WireGuard's IPC state) uses 64 hex digits. Compare them only through here.
public enum WireGuardKey {
    /// The base64 spelling of a key given as base64 or as 64 hex digits;
    /// anything else comes back trimmed but otherwise unchanged.
    public static func canonical(_ key: String) -> String {
        let t = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count == 64, let raw = hexBytes(t) else { return t }
        return Data(raw).base64EncodedString()
    }

    /// True when both name the same key, whichever spelling each uses.
    public static func same(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a == b || canonical(a) == canonical(b)
    }

    private static func hexBytes(_ s: String) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(s.count / 2)
        var high: UInt8?
        for c in s.utf8 {
            let v: UInt8
            switch c {
            case 48...57: v = c - 48
            case 97...102: v = c - 87
            case 65...70: v = c - 55
            default: return nil
            }
            if let h = high { out.append(h << 4 | v); high = nil } else { high = v }
        }
        return high == nil ? out : nil
    }
}

/// The one byte-count format of the app (main window, console pages, device
/// pages, tray): decimal units ("kB", "MB"), in the app's language, and a
/// plain "0 B" instead of a spelled-out zero.
public enum ByteText {
    public static func string(_ count: Int64, locale: Locale = .current) -> String {
        if count <= 0 { return "0 B" }
        return count.formatted(.byteCount(style: .decimal, spellsOutZero: false).locale(locale))
    }

    public static func string(_ count: UInt64, locale: Locale = .current) -> String {
        string(Int64(clamping: count), locale: locale)
    }
}
