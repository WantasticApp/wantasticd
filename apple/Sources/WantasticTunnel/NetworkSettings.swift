import Foundation

/// The network settings the Go core wants applied to the tunnel
/// (`wt_network_settings`, CONTRACT.md A.5). Missing keys decode as empty so
/// an older or newer core still yields something usable.
public struct NetworkSettings: Codable, Equatable, Sendable {
    /// Interface addresses in CIDR form, IPv4 and IPv6 mixed.
    public var addresses: [String]
    /// 0 leaves the system default.
    public var mtu: Int
    public var includedRoutes: [String]
    /// Routes kept off the tunnel, at least the hub/LB endpoint when the
    /// default route is on.
    public var excludedRoutes: [String]
    /// Route all traffic through the tunnel (using an exit node).
    public var defaultRoute: Bool
    public var dnsServers: [String]
    /// Empty means the tunnel resolvers answer every query, the way the
    /// daemon puts them first in the system DNS.
    public var dnsMatchDomains: [String]
    public var tunnelRemoteAddress: String

    public init(
        addresses: [String] = [], mtu: Int = 0, includedRoutes: [String] = [],
        excludedRoutes: [String] = [], defaultRoute: Bool = false, dnsServers: [String] = [],
        dnsMatchDomains: [String] = [], tunnelRemoteAddress: String = ""
    ) {
        self.addresses = addresses
        self.mtu = mtu
        self.includedRoutes = includedRoutes
        self.excludedRoutes = excludedRoutes
        self.defaultRoute = defaultRoute
        self.dnsServers = dnsServers
        self.dnsMatchDomains = dnsMatchDomains
        self.tunnelRemoteAddress = tunnelRemoteAddress
    }

    enum CodingKeys: String, CodingKey {
        case addresses, mtu
        case includedRoutes = "included_routes"
        case excludedRoutes = "excluded_routes"
        case defaultRoute = "default_route"
        case dnsServers = "dns_servers"
        case dnsMatchDomains = "dns_match_domains"
        case tunnelRemoteAddress = "tunnel_remote_address"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        addresses = try c.decodeIfPresent([String].self, forKey: .addresses) ?? []
        mtu = try c.decodeIfPresent(Int.self, forKey: .mtu) ?? 0
        includedRoutes = try c.decodeIfPresent([String].self, forKey: .includedRoutes) ?? []
        excludedRoutes = try c.decodeIfPresent([String].self, forKey: .excludedRoutes) ?? []
        defaultRoute = try c.decodeIfPresent(Bool.self, forKey: .defaultRoute) ?? false
        dnsServers = try c.decodeIfPresent([String].self, forKey: .dnsServers) ?? []
        dnsMatchDomains = try c.decodeIfPresent([String].self, forKey: .dnsMatchDomains) ?? []
        tunnelRemoteAddress = try c.decodeIfPresent(String.self, forKey: .tunnelRemoteAddress) ?? ""
    }
}

/// An address with a prefix length, parsed from "10.6.85.98/32",
/// "fd00::1/64" or a bare address (a host prefix).
struct IPNetwork: Equatable, Sendable {
    enum Family: Sendable { case v4, v6 }

    let family: Family
    /// Network-order address bytes (4 or 16).
    let bytes: [UInt8]
    let prefix: Int

    init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let host = String(parts[0])
        if let raw = IPNetwork.parse(host, family: AF_INET, size: 4) {
            (family, bytes) = (.v4, raw)
        } else if let raw = IPNetwork.parse(host, family: AF_INET6, size: 16) {
            (family, bytes) = (.v6, raw)
        } else {
            return nil
        }
        let maxPrefix = bytes.count * 8
        if parts.count == 2 {
            guard let p = Int(parts[1]), (0...maxPrefix).contains(p) else { return nil }
            prefix = p
        } else {
            prefix = maxPrefix
        }
    }

    /// The address as written by inet_ntop.
    var address: String { IPNetwork.format(bytes, family: family) }

    /// The address with its host bits cleared (the route destination).
    var networkAddress: String {
        var out = bytes
        for i in out.indices {
            let bitsLeft = prefix - i * 8
            if bitsLeft <= 0 {
                out[i] = 0
            } else if bitsLeft < 8 {
                out[i] &= UInt8(truncatingIfNeeded: 0xFF << (8 - bitsLeft))
            }
        }
        return IPNetwork.format(out, family: family)
    }

    /// Dotted IPv4 netmask for the prefix ("255.255.255.224" for /27).
    var subnetMask: String {
        let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << UInt32(32 - prefix)
        return [24, 16, 8, 0].map { String((mask >> UInt32($0)) & 0xFF) }.joined(separator: ".")
    }

    private static func parse(_ host: String, family: Int32, size: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: size)
        let ok = buf.withUnsafeMutableBytes { inet_pton(family, host, $0.baseAddress) }
        return ok == 1 ? buf : nil
    }

    private static func format(_ bytes: [UInt8], family: Family) -> String {
        var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let af = family == .v4 ? AF_INET : AF_INET6
        let result = bytes.withUnsafeBytes { inet_ntop(af, $0.baseAddress, &out, socklen_t(out.count)) }
        guard result != nil else { return "" }
        return String(decoding: out.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
