import Foundation
import NetworkExtension
import Testing
@testable import WantasticTunnel

/// The example from CONTRACT.md A.5.
let contractExample = """
{
  "addresses": ["10.6.85.98/32"],
  "mtu": 1420,
  "included_routes": ["10.6.85.96/27"],
  "excluded_routes": ["172.239.44.171/32"],
  "default_route": false,
  "dns_servers": ["10.6.85.97"],
  "dns_match_domains": [],
  "tunnel_remote_address": "172.239.44.171"
}
"""

private func v4Routes(_ routes: [NEIPv4Route]?) -> [String] {
    (routes ?? []).map { "\($0.destinationAddress)/\($0.destinationSubnetMask)" }
}

private func v6Routes(_ routes: [NEIPv6Route]?) -> [String] {
    (routes ?? []).map { "\($0.destinationAddress)/\($0.destinationNetworkPrefixLength)" }
}

@Suite struct NetworkSettingsMapperTests {
    @Test func decodesTheContractExample() throws {
        let s = try NetworkSettingsMapper.decode(contractExample)
        #expect(s == NetworkSettings(
            addresses: ["10.6.85.98/32"], mtu: 1420, includedRoutes: ["10.6.85.96/27"],
            excludedRoutes: ["172.239.44.171/32"], defaultRoute: false, dnsServers: ["10.6.85.97"],
            dnsMatchDomains: [], tunnelRemoteAddress: "172.239.44.171"))
    }

    @Test func missingKeysDecodeAsEmpty() throws {
        let s = try NetworkSettingsMapper.decode(#"{"addresses":["10.0.0.2/32"]}"#)
        #expect(s == NetworkSettings(addresses: ["10.0.0.2/32"]))
    }

    @Test func unreadableJSONThrows() {
        #expect(throws: NetworkSettingsError.self) { try NetworkSettingsMapper.decode("not json") }
    }

    @Test func splitTunnelWithoutDefaultRoute() throws {
        let ne = try NetworkSettingsMapper.map(json: contractExample)
        #expect(ne.tunnelRemoteAddress == "172.239.44.171")
        let v4 = try #require(ne.ipv4Settings)
        #expect(v4.addresses == ["10.6.85.98"])
        #expect(v4.subnetMasks == ["255.255.255.255"])
        #expect(v4Routes(v4.includedRoutes) == ["10.6.85.96/255.255.255.224"])
        #expect(ne.ipv6Settings == nil)
    }

    @Test func excludesTheHubRoute() throws {
        let ne = try NetworkSettingsMapper.map(json: contractExample)
        #expect(v4Routes(ne.ipv4Settings?.excludedRoutes) == ["172.239.44.171/255.255.255.255"])
    }

    @Test func defaultRouteOnKeepsSpecificRoutesAndHubExclusion() throws {
        var s = try NetworkSettingsMapper.decode(contractExample)
        s.defaultRoute = true
        let v4 = try #require(try NetworkSettingsMapper.map(s).ipv4Settings)
        #expect(v4Routes(v4.includedRoutes) == ["10.6.85.96/255.255.255.224", "0.0.0.0/0.0.0.0"])
        #expect(v4Routes(v4.excludedRoutes) == ["172.239.44.171/255.255.255.255"])
    }

    @Test func defaultRouteOffAddsNoDefault() throws {
        let v4 = try #require(try NetworkSettingsMapper.map(json: contractExample).ipv4Settings)
        #expect(!v4Routes(v4.includedRoutes).contains("0.0.0.0/0.0.0.0"))
    }

    @Test func ipv6AddressesAndRoutes() throws {
        let s = NetworkSettings(
            addresses: ["10.6.85.98/32", "fd7a:115c:a1e0::5/128"],
            includedRoutes: ["10.6.85.96/27", "fd7a:115c:a1e0::/48"],
            excludedRoutes: ["172.239.44.171/32", "2600:3c00::f03c:1/128"],
            defaultRoute: true, tunnelRemoteAddress: "172.239.44.171")
        let ne = try NetworkSettingsMapper.map(s)
        #expect(ne.ipv4Settings?.addresses == ["10.6.85.98"])
        let v6 = try #require(ne.ipv6Settings)
        #expect(v6.addresses == ["fd7a:115c:a1e0::5"])
        #expect(v6.networkPrefixLengths == [128])
        #expect(v6Routes(v6.includedRoutes) == ["fd7a:115c:a1e0::/48", "::/0"])
        #expect(v6Routes(v6.excludedRoutes) == ["2600:3c00::f03c:1/128"])
    }

    /// What the core sends with an exit node in use: IPv4-only addresses
    /// and the two global IPv6 halves, which must still reach the system.
    @Test func ipv6LeakBlockWithoutAnIPv6Address() throws {
        var s = try NetworkSettingsMapper.decode(contractExample)
        s.includedRoutes = ["10.6.85.96/27", "::/1", "8000::/1"]
        s.defaultRoute = true
        let v6 = try #require(try NetworkSettingsMapper.map(s).ipv6Settings)
        #expect(v6.addresses == ["fd00:7761:6e74::1"])
        #expect(v6.networkPrefixLengths == [128])
        #expect(v6Routes(v6.includedRoutes) == ["::/1", "8000::/1", "::/0"])
    }

    @Test func ipv6RoutesWithoutAnIPv6AddressOrDefaultRoute() throws {
        let ne = try NetworkSettingsMapper.map(NetworkSettings(
            addresses: ["10.0.0.2/32"], includedRoutes: ["fd7a:115c:a1e0::/48"]))
        #expect(ne.ipv6Settings?.addresses == ["fd00:7761:6e74::1"])
        #expect(v6Routes(ne.ipv6Settings?.includedRoutes) == ["fd7a:115c:a1e0::/48"])
    }

    @Test func ipv6OnlyLeavesIPv4Unset() throws {
        let ne = try NetworkSettingsMapper.map(NetworkSettings(addresses: ["fd00::2/64"], includedRoutes: ["fd00::/64"]))
        #expect(ne.ipv4Settings == nil)
        #expect(ne.ipv6Settings?.networkPrefixLengths == [64])
    }

    @Test func routesAreMaskedToTheirNetwork() throws {
        let ne = try NetworkSettingsMapper.map(NetworkSettings(
            addresses: ["10.6.85.98/27", "fd00::5/64"], includedRoutes: ["10.6.85.98/27", "fd00::5/64"]))
        #expect(v4Routes(ne.ipv4Settings?.includedRoutes) == ["10.6.85.96/255.255.255.224"])
        #expect(v6Routes(ne.ipv6Settings?.includedRoutes) == ["fd00::/64"])
        // Interface addresses keep their host part.
        #expect(ne.ipv4Settings?.addresses == ["10.6.85.98"])
        #expect(ne.ipv4Settings?.subnetMasks == ["255.255.255.224"])
    }

    /// No catch-all: without match domains the tunnel resolvers do not
    /// become the default for every query.
    @Test func dnsWithoutMatchDomainsIsNotACatchAll() throws {
        let dns = try #require(try NetworkSettingsMapper.map(json: contractExample).dnsSettings)
        #expect(dns.servers == ["10.6.85.97"])
        #expect(dns.matchDomains == nil)
        #expect(dns.matchDomainsNoSearch)
    }

    @Test func dnsMatchDomains() throws {
        var s = try NetworkSettingsMapper.decode(contractExample)
        s.dnsMatchDomains = ["wantastic.internal", "corp.example"]
        let dns = try #require(try NetworkSettingsMapper.map(s).dnsSettings)
        #expect(dns.matchDomains == ["wantastic.internal", "corp.example"])
    }

    /// Match domains must not become search domains, or unqualified lookups
    /// would be completed with them and sent to the hub.
    @Test func matchDomainsAreNotSearchDomains() throws {
        var s = try NetworkSettingsMapper.decode(contractExample)
        s.dnsMatchDomains = ["wantastic.internal", "0.99.10.in-addr.arpa"]
        let dns = try #require(try NetworkSettingsMapper.map(s).dnsSettings)
        #expect(dns.matchDomainsNoSearch)
        #expect(dns.searchDomains == nil)
    }

    @Test func noDNSServersMeansNoDNSSettings() throws {
        var s = try NetworkSettingsMapper.decode(contractExample)
        s.dnsServers = []
        #expect(try NetworkSettingsMapper.map(s).dnsSettings == nil)
    }

    @Test func mtu() throws {
        #expect(try NetworkSettingsMapper.map(json: contractExample).mtu == 1420)
        var s = try NetworkSettingsMapper.decode(contractExample)
        s.mtu = 0
        #expect(try NetworkSettingsMapper.map(s).mtu == nil)
    }

    @Test func blankRemoteAddressFallsBack() throws {
        let ne = try NetworkSettingsMapper.map(NetworkSettings(addresses: ["10.0.0.2/32"]))
        #expect(ne.tunnelRemoteAddress == "127.0.0.1")
    }

    @Test(arguments: ["10.0.0.300/32", "10.0.0.1/33", "fd00::1/129", "hub.example/32", "10.0.0.0/x", ""])
    func invalidCIDRThrows(_ cidr: String) {
        #expect(throws: NetworkSettingsError.invalidCIDR(cidr)) {
            try NetworkSettingsMapper.map(NetworkSettings(addresses: ["10.0.0.2/32"], excludedRoutes: [cidr]))
        }
    }

    @Test func bareAddressIsAHostRoute() throws {
        let ne = try NetworkSettingsMapper.map(NetworkSettings(addresses: ["10.0.0.2"], excludedRoutes: ["172.239.44.171"]))
        #expect(ne.ipv4Settings?.subnetMasks == ["255.255.255.255"])
        #expect(v4Routes(ne.ipv4Settings?.excludedRoutes) == ["172.239.44.171/255.255.255.255"])
    }
}
