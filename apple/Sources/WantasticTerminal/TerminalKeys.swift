import Foundation

/// The iOS terminal's accessory key row (MAC_MAIN_WINDOW.md section 7.4):
/// Esc · Ctrl (sticky) · Tab · ↑ ↓ ← → · | ~ / - · Paste. Pure, so the
/// bytes each key sends are unit tested on the Mac.
public enum TerminalKey: String, CaseIterable, Sendable, Identifiable {
    case esc, ctrl, tab, up, down, left, right, pipe, tilde, slash, dash, paste

    public var id: String { rawValue }

    /// The key's face: text for characters, an SF Symbol name otherwise.
    public var face: (text: String?, symbol: String?) {
        switch self {
        case .esc: return ("esc", nil)
        case .ctrl: return ("ctrl", nil)
        case .tab: return (nil, "arrow.right.to.line")
        case .up: return (nil, "arrow.up")
        case .down: return (nil, "arrow.down")
        case .left: return (nil, "arrow.left")
        case .right: return (nil, "arrow.right")
        case .pipe: return ("|", nil)
        case .tilde: return ("~", nil)
        case .slash: return ("/", nil)
        case .dash: return ("-", nil)
        case .paste: return (nil, "doc.on.clipboard")
        }
    }

    /// The catalog key of its accessibility label.
    public var labelKey: String { "key." + rawValue }

    /// The character a character key types.
    public var character: Character? {
        switch self {
        case .pipe: return "|"
        case .tilde: return "~"
        case .slash: return "/"
        case .dash: return "-"
        default: return nil
        }
    }

    /// Arrow keys repeat while held.
    public var repeats: Bool { [.up, .down, .left, .right].contains(self) }
}

public enum TerminalKeys {
    /// The accessory row, in order (never mirrored: a terminal is left to
    /// right also in Arabic).
    public static let accessoryRow: [TerminalKey] = TerminalKey.allCases

    /// What a key sends. nil for Ctrl (a modifier) and Paste (the
    /// pasteboard). Arrows follow the remote's cursor-key mode (DECCKM).
    public static func bytes(_ key: TerminalKey, applicationCursor: Bool, control: Bool = false) -> [UInt8]? {
        switch key {
        case .esc: return [0x1B]
        case .tab: return [0x09]
        case .up: return applicationCursor ? [0x1B, 0x4F, 0x41] : [0x1B, 0x5B, 0x41]
        case .down: return applicationCursor ? [0x1B, 0x4F, 0x42] : [0x1B, 0x5B, 0x42]
        case .right: return applicationCursor ? [0x1B, 0x4F, 0x43] : [0x1B, 0x5B, 0x43]
        case .left: return applicationCursor ? [0x1B, 0x4F, 0x44] : [0x1B, 0x5B, 0x44]
        case .pipe, .tilde, .slash, .dash:
            let c = key.character!
            if control, let byte = Self.control(c) { return [byte] }
            return Array(String(c).utf8)
        case .ctrl, .paste: return nil
        }
    }

    /// Ctrl + a character: a–z and @ [ \ ] ^ _ map to 0x00–0x1F, ? to DEL,
    /// space to NUL, and / to the same as _ (as terminals do). nil for
    /// characters that have no control form.
    public static func control(_ c: Character) -> UInt8? {
        guard let ascii = c.asciiValue else { return nil }
        switch ascii {
        case 0x61...0x7A: return ascii - 0x60          // a–z
        case 0x41...0x5A: return ascii - 0x40          // A–Z
        case 0x40, 0x5B, 0x5C, 0x5D, 0x5E, 0x5F: return ascii - 0x40   // @ [ \ ] ^ _
        case 0x20: return 0x00                         // space
        case 0x3F: return 0x7F                         // ?
        case 0x2F: return 0x1F                         // /
        case 0x2D: return 0x1F                         // - (as _)
        default: return nil
        }
    }

    /// A paste of more than 5 lines asks first (section 7.3): the line
    /// count when it must, else nil.
    public static func pasteNeedsConfirmation(_ text: String) -> Int? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        return lines > 5 ? lines : nil
    }

    /// The terminal font size steps (⌘+ / ⌘−), clamped.
    public static let fontRange: ClosedRange<Double> = 9...24
    public static func fontSize(_ current: Double, step: Int) -> Double {
        if step == 0 { return 13 }
        return min(fontRange.upperBound, max(fontRange.lowerBound, current + Double(step)))
    }
}
