import Foundation
import WantasticConsoleAPI

/// How the direct tools open (MAC_MAIN_WINDOW.md sections 6.4–6.7): the
/// URLs, files and app identities. Wantastic never handles VNC, RDP or
/// Winbox passwords: the system or vendor app asks for them itself.
public enum LaunchTargets {
    /// Microsoft's Windows App (formerly Microsoft Remote Desktop).
    public static let windowsAppBundleID = "com.microsoft.rdc.macos"
    public static let windowsAppStoreURL = URL(string: "macappstore://apps.apple.com/app/id1295203466")!
    /// MikroTik WinBox for macOS (WinBox 4). The bundle id is not documented,
    /// so both spellings seen in the wild are tried, then the app by name.
    public static let winboxBundleIDs = ["com.mikrotik.winbox", "com.mikrotik.WinBox", "com.mikrotik.winbox4"]
    public static let winboxAppNames = ["WinBox.app", "Winbox.app", "WinBox 4.app"]
    public static let winboxDownloadURL = URL(string: "https://mikrotik.com/download")!
    public static let winboxPort = 8291

    /// A host for a URL: IPv6 in brackets, any prefix length dropped.
    public static func urlHost(_ address: String) -> String {
        let host = address.split(separator: "/").first.map(String.init) ?? address
        return host.contains(":") ? "[\(host)]" : host
    }

    /// The bare address ("10.0.0.2/32" → "10.0.0.2").
    public static func bareAddress(_ address: String) -> String {
        (address.split(separator: "/").first.map(String.init) ?? address).trimmingCharacters(in: .whitespaces)
    }

    /// `vnc://ip` (5900 is implicit) or `vnc://ip:port`: the system Screen
    /// Sharing app opens and asks for credentials itself.
    public static func vncURL(address: String, port: Int = 5900) -> URL? {
        let host = urlHost(address)
        return URL(string: port == 5900 ? "vnc://\(host)" : "vnc://\(host):\(port)")
    }

    /// `http(s)://ip:port/`.
    public static func webURL(address: String, port: Int, https: Bool) -> URL? {
        let host = urlHost(address)
        let scheme = https ? "https" : "http"
        let defaultPort = https ? 443 : 80
        return URL(string: port == defaultPort ? "\(scheme)://\(host)/" : "\(scheme)://\(host):\(port)/")
    }

    /// "ssh -p 2222 admin@10.0.0.2" for the system Terminal.
    public static func sshCommand(user: String, address: String, port: Int = 22) -> String {
        let host = bareAddress(address)
        let target = user.isEmpty ? host : "\(user)@\(host)"
        return port == 22 ? "ssh \(target)" : "ssh -p \(port) \(target)"
    }

    /// Windows App for iPhone and iPad (formerly Remote Desktop Mobile).
    public static let windowsAppIOSStoreURL = URL(string: "https://apps.apple.com/app/id714464092")!

    /// iPhone/iPad Remote Desktop: Microsoft's legacy `rdp://` URI scheme,
    /// which the Windows App for iOS opens ("full address" only; it asks for
    /// the user and password itself). Spaces are percent-encoded, as in
    /// Microsoft's example `rdp://full%20address=s:mypc:3389`.
    public static func rdpURI(address: String, port: Int = 3389) -> URL? {
        let host = bareAddress(address)
        guard !host.isEmpty else { return nil }
        let full = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        // Not a valid RFC 3986 authority (URL(string:) refuses it): the
        // lenient CFURL parser keeps Microsoft's exact form.
        return CFURLCreateWithString(nil, "rdp://full%20address=s:\(full)" as CFString, nil) as URL?
    }

    /// WinBox's command-line arguments: address and user, never a password.
    public static func winboxArguments(address: String, user: String) -> [String] {
        let host = bareAddress(address)
        let target = host.contains(":") ? "[\(host)]:\(winboxPort)" : "\(host):\(winboxPort)"
        return user.isEmpty ? [target] : [target, user]
    }
}

/// A Remote Desktop connection file (section 6.7): no user name and no
/// password; the Windows App asks.
public enum RDPFile {
    public static func contents(address: String, port: Int = 3389, nla: Bool) -> String {
        let host = LaunchTargets.bareAddress(address)
        let full = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        return [
            "full address:s:\(full)",
            "prompt for credentials:i:1",
            "administrative session:i:0",
            "screen mode id:i:2",
            "use multimon:i:0",
            "authentication level:i:2",
            "enablecredsspsupport:i:\(nla ? 1 : 0)",
        ].joined(separator: "\r\n") + "\r\n"
    }

    /// A file name from the device name: letters, digits, dash and dot only.
    public static func fileName(for deviceName: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = String(String.UnicodeScalarView(deviceName.unicodeScalars.map { allowed.contains($0) ? $0 : "-" }))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return (cleaned.isEmpty ? "device" : String(cleaned.prefix(64))) + ".rdp"
    }

    /// The app's temporary `rdp/` folder (overwritten per device, removed at quit).
    public static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("rdp", isDirectory: true)
    }

    /// Writes the file for one device and returns it.
    public static func write(deviceName: String, address: String, port: Int, nla: Bool) throws -> URL {
        let dir = directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileName(for: deviceName))
        try Data(contents(address: address, port: port, nla: nla).utf8).write(to: url, options: .atomic)
        return url
    }

    public static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Section 6.4: which web port to open, the web console's `deviceWebPort`
/// ranking (confirmed HTML first, HTTPS before HTTP, then the lowest port),
/// then family defaults. Nothing is probed.
public enum WebPortPicker {
    static let httpPorts = [80, 8080, 8000, 8888, 3000, 5000, 8081, 8082, 9000, 9090]
    static let httpsPorts = [443, 8443, 9443]
    static let httpServices = ["http", "webcache", "nginx", "apache", "lighttpd"]
    static let httpsServices = ["https", "https-alt", "ssl", "tls"]
    static let nonPageServices = ["json", "api", "soap", "xml", "winbox", "ssh"]

    public struct Choice: Sendable, Equatable {
        public var port: Int
        public var https: Bool
        /// From the hub's scan (else a family default).
        public var scanned: Bool
    }

    public static func isWebApp(_ p: DiscoveredPort) -> Bool {
        if p.protocol.lowercased() == "udp" { return false }
        if p.isWebpage { return true }
        let service = p.service.lowercased()
        if nonPageServices.contains(where: service.contains) { return false }
        if service.contains("http-html") || service.contains("webfig") { return true }
        if (httpServices + httpsServices + ["http-alt", "http-proxy"]).contains(where: service.contains) { return true }
        return httpPorts.contains(p.port) || httpsPorts.contains(p.port)
    }

    public static func isHTTPS(_ p: DiscoveredPort) -> Bool {
        if p.protocol.lowercased() == "udp" { return false }
        let service = p.service.lowercased()
        return httpsServices.contains(where: service.contains) || httpsPorts.contains(p.port)
    }

    /// The scanned web port, or nil.
    public static func scanned(_ ports: [DiscoveredPort]) -> Choice? {
        let web = ports.filter { (1...65_535).contains($0.port) && isWebApp($0) }
        func rank(_ p: DiscoveredPort) -> Int { (p.isWebpage ? 0 : 2) + (isHTTPS(p) ? 0 : 1) }
        guard let best = web.sorted(by: { rank($0) != rank($1) ? rank($0) < rank($1) : $0.port < $1.port }).first else {
            return nil
        }
        return Choice(port: best.port, https: isHTTPS(best), scanned: true)
    }

    /// The scanned port, else 80 for families known to serve a web UI
    /// (RouterOS, OpenWrt, airOS, OLT/ONU); nil when nothing suggests one.
    public static func choose(ports: [DiscoveredPort], family: String) -> Choice? {
        if let s = scanned(ports) { return s }
        let f = family.lowercased()
        let webFamilies = ["routeros", "mikrotik", "openwrt", "airos", "ubiquiti", "olt", "onu", "router", "cpe"]
        if webFamilies.contains(where: f.contains) { return Choice(port: 80, https: false, scanned: false) }
        return nil
    }
}
