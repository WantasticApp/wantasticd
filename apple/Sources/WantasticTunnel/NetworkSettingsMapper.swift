import Foundation
import NetworkExtension

/// Errors turning the core's settings into NetworkExtension settings.
public enum NetworkSettingsError: Error, Equatable, Sendable {
    /// `wt_network_settings` returned nothing or JSON that does not decode.
    case unreadable(String)
    /// An address or route is not a valid CIDR. Never dropped silently: a
    /// lost hub exclusion with the default route on would loop the tunnel
    /// into itself.
    case invalidCIDR(String)
}

/// Turns the core's settings (CONTRACT.md A.5) into the
/// `NEPacketTunnelNetworkSettings` the provider hands to the system. Pure:
/// no provider or running extension needed.
public enum NetworkSettingsMapper {
    /// Used when the core does not name the hub; NetworkExtension requires
    /// some remote address (WireGuardKit does the same).
    static let fallbackRemoteAddress = "127.0.0.1"
    /// The interface's IPv6 address when the core routes IPv6 into the
    /// tunnel but has no IPv6 address of its own (a ULA host address that no
    /// peer owns, so nothing answers from it).
    static let placeholderIPv6Address = IPNetwork("fd00:7761:6e74::1/128")!

    public static func decode(_ json: String) throws -> NetworkSettings {
        do {
            return try JSONDecoder().decode(NetworkSettings.self, from: Data(json.utf8))
        } catch {
            throw NetworkSettingsError.unreadable(String(describing: error))
        }
    }

    public static func map(json: String) throws -> NEPacketTunnelNetworkSettings {
        try map(decode(json))
    }

    public static func map(_ s: NetworkSettings) throws -> NEPacketTunnelNetworkSettings {
        let remote = s.tunnelRemoteAddress.trimmingCharacters(in: .whitespaces)
        let out = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: remote.isEmpty ? fallbackRemoteAddress : remote)

        let addresses = try s.addresses.map(network)
        let included = try s.includedRoutes.map(network)
        let excluded = try s.excludedRoutes.map(network)

        let v4Addresses = addresses.filter { $0.family == .v4 }
        if !v4Addresses.isEmpty {
            let v4 = NEIPv4Settings(addresses: v4Addresses.map(\.address), subnetMasks: v4Addresses.map(\.subnetMask))
            var routes = included.filter { $0.family == .v4 }.map(ipv4Route)
            if s.defaultRoute { routes.append(NEIPv4Route.default()) }
            v4.includedRoutes = routes
            v4.excludedRoutes = excluded.filter { $0.family == .v4 }.map(ipv4Route)
            out.ipv4Settings = v4
        }

        // IPv6 routes can only be set with at least one IPv6 address. Tenant
        // addresses are IPv4 only, yet with an exit node the core sends the
        // `::/1` and `8000::/1` halves so IPv6 goes into the tunnel and is
        // dropped there instead of leaking around the exit. Those routes need
        // an address, so the interface gets a placeholder one.
        var v6Addresses = addresses.filter { $0.family == .v6 }
        let v6Included = included.filter { $0.family == .v6 }
        let v6Excluded = excluded.filter { $0.family == .v6 }
        if v6Addresses.isEmpty, s.defaultRoute || !v6Included.isEmpty || !v6Excluded.isEmpty {
            v6Addresses = [placeholderIPv6Address]
        }
        if !v6Addresses.isEmpty {
            let v6 = NEIPv6Settings(
                addresses: v6Addresses.map(\.address),
                networkPrefixLengths: v6Addresses.map { NSNumber(value: $0.prefix) })
            var routes = v6Included.map(ipv6Route)
            if s.defaultRoute { routes.append(NEIPv6Route.default()) }
            v6.includedRoutes = routes
            v6.excludedRoutes = v6Excluded.map(ipv6Route)
            out.ipv6Settings = v6
        }

        if !s.dnsServers.isEmpty {
            let dns = NEDNSSettings(servers: s.dnsServers)
            // Split DNS: only names under the match domains (the tenant's
            // wantastic.internal names and reverse zones) go to the tunnel
            // resolvers; every other lookup stays with the user's own
            // resolver. There is no [""] catch-all: with no match domains the
            // resolvers are used only when the tunnel is the default route
            // (an exit node), where Apple ignores matchDomains and sends all
            // DNS through the tunnel anyway.
            let domains = s.dnsMatchDomains.filter { !$0.isEmpty }
            dns.matchDomains = domains.isEmpty ? nil : domains
            // NEDNSSettings appends match domains to the search list unless
            // this is set (default false). As search domains they would turn
            // a single-word lookup into "<word>.wantastic.internal" or
            // "<word>.0.99.10.in-addr.arpa" and send it to the hub.
            dns.matchDomainsNoSearch = true
            out.dnsSettings = dns
        }

        if s.mtu > 0 {
            out.mtu = NSNumber(value: s.mtu)
        }
        return out
    }

    private static func network(_ text: String) throws -> IPNetwork {
        guard let n = IPNetwork(text) else { throw NetworkSettingsError.invalidCIDR(text) }
        return n
    }

    private static func ipv4Route(_ n: IPNetwork) -> NEIPv4Route {
        NEIPv4Route(destinationAddress: n.networkAddress, subnetMask: n.subnetMask)
    }

    private static func ipv6Route(_ n: IPNetwork) -> NEIPv6Route {
        NEIPv6Route(destinationAddress: n.networkAddress, networkPrefixLength: NSNumber(value: n.prefix))
    }
}
