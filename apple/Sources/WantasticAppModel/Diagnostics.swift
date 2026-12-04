import Foundation

/// The text Settings › Diagnostics copies and shares (ios/APP_PLAN.md
/// section 4.4): what the app knows, then the core's `diagnostics` reply
/// (or, with the tunnel down, the tail of its log). The core withholds
/// private keys; `redact` is the app's second line, so a key can never leave
/// the phone even if a log line carried one.
public struct DiagnosticsReport: Equatable, Sendable {
    public var appVersion: String
    public var build: String
    public var osVersion: String
    public var model: String
    public var vpnStatus: String
    public var lastError: String
    /// The extension's footprint and headroom (host.memory), bytes; nil when
    /// the extension does not run.
    public var memory: (footprint: UInt64, available: UInt64)?
    /// The core's reply, or the log tail, or "".
    public var core: String
    public var coreSource: String

    public init(appVersion: String, build: String, osVersion: String, model: String, vpnStatus: String,
                lastError: String = "", memory: (footprint: UInt64, available: UInt64)? = nil, core: String = "",
                coreSource: String = "") {
        self.appVersion = appVersion
        self.build = build
        self.osVersion = osVersion
        self.model = model
        self.vpnStatus = vpnStatus
        self.lastError = lastError
        self.memory = memory
        self.core = core
        self.coreSource = coreSource
    }

    public static func == (a: DiagnosticsReport, b: DiagnosticsReport) -> Bool {
        a.text == b.text
    }

    /// Lines kept from the core's log when the tunnel is down.
    public static let logTailLines = 500

    public var text: String {
        var lines = [
            "Wantastic for iOS \(appVersion) (\(build))",
            "iOS \(osVersion) · \(model)",
            "VPN: \(vpnStatus)",
        ]
        if !lastError.isEmpty { lines.append("Last error: \(lastError)") }
        if let memory {
            lines.append("Extension memory: phys_footprint \(memory.footprint) B, available \(memory.available) B")
        }
        if !core.isEmpty {
            lines.append("")
            lines.append("--- \(coreSource) ---")
            lines.append(core)
        }
        return Self.redact(lines.joined(separator: "\n"))
    }

    /// The last `count` lines of a log.
    public static func tail(_ log: String, lines count: Int = logTailLines) -> String {
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(count).joined(separator: "\n")
    }

    /// Drops private keys: JSON fields named like a private key, and a
    /// 44-character base64 key that follows the word "private" on a line.
    public static func redact(_ text: String) -> String {
        var out = text
        let field = /"(private_?[kK]ey|PrivateKey|private-key)"\s*:\s*"[^"]*"/
        out = out.replacing(field) { m in "\"\(m.output.1)\": \"[redacted]\"" }
        let inline = /(?i)(private[^\n]{0,40}?)([A-Za-z0-9+\/]{43}=)/
        out = out.replacing(inline) { m in "\(m.output.1)[redacted]" }
        return out
    }
}
