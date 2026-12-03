package device

import (
	"net/netip"
	"strconv"
	"strings"
)

// tenantDNSDomainBase is the suffix every name the hub's tenant DNS serves
// ends in: "<account>.wantastic.internal" and the router/gateway names
// under it (hub internal/server/tenant_dns.go, tenantDNSDomain). The
// account label is not in the device configuration, so the whole base is
// matched: the hub never sends a name under it upstream.
const tenantDNSDomainBase = "wantastic.internal"

// maxReverseZonesPerPrefix bounds the in-addr.arpa zones one tenant prefix
// adds (a /10 is 64 /16 zones; anything wider is left out).
const maxReverseZonesPerPrefix = 256

// splitTenantDNS is the macOS and iOS app's DNS: only names of the
// account's private network go to the hub's resolver; every other query
// stays on the user's own resolver (guideline 5.4: nothing is disclosed to
// a third party, and the hub forwards nothing upstream for the Mac).
//
// It keeps the DNS servers inside the tenant's routes (the hub's tenant
// resolver; a public fallback such as 1.1.1.1 would receive the account's
// names outside the tunnel) and returns the match domains: the tenant DNS
// base and the reverse zones of the tenant's IPv4 prefixes, so a peer's
// address resolves to its name. With no tenant resolver left both are
// empty and the host applies no DNS settings at all.
func splitTenantDNS(servers []netip.Addr, allowedIPs []string) (kept []string, domains []string) {
	kept, domains = []string{}, []string{}
	var tenant []netip.Prefix
	for _, raw := range allowedIPs {
		p, err := netip.ParsePrefix(strings.TrimSpace(raw))
		if err != nil {
			continue
		}
		p = p.Masked()
		// A default or near-default route is not a tenant prefix.
		if p.Addr().Is4() && p.Bits() < 8 || p.Addr().Is6() && p.Bits() < 16 {
			continue
		}
		tenant = append(tenant, p)
	}
	for _, s := range servers {
		for _, p := range tenant {
			if p.Contains(s) {
				kept = append(kept, s.String())
				break
			}
		}
	}
	if len(kept) == 0 {
		return kept, domains
	}
	seen := map[string]bool{tenantDNSDomainBase: true}
	domains = append(domains, tenantDNSDomainBase)
	for _, p := range tenant {
		for _, zone := range reverseZones(p) {
			if !seen[zone] {
				seen[zone] = true
				domains = append(domains, zone)
			}
		}
	}
	return kept, domains
}

// reverseZones returns the in-addr.arpa zones of an IPv4 prefix: up to a
// /24, the zones that cover it exactly ("0.99.10.in-addr.arpa" for
// 10.99.0.0/24; four /24 zones for a /22); a longer prefix gets its /24's
// zone (a tenant /27 is one zone, not 32). IPv6 prefixes and prefixes that
// would need more than maxReverseZonesPerPrefix zones give none.
func reverseZones(p netip.Prefix) []string {
	if !p.Addr().Is4() {
		return nil
	}
	bits := p.Bits()
	if bits > 24 {
		p = netip.PrefixFrom(p.Addr(), 24).Masked()
		bits = 24
	}
	octets := (bits + 7) / 8
	if octets == 0 {
		return nil
	}
	count := 1 << (octets*8 - bits)
	if count > maxReverseZonesPerPrefix {
		return nil
	}
	base := p.Masked().Addr().As4()
	start := uint32(base[0])<<24 | uint32(base[1])<<16 | uint32(base[2])<<8 | uint32(base[3])
	step := uint32(1) << (32 - octets*8)
	zones := make([]string, 0, count)
	for i := 0; i < count; i++ {
		a := start + uint32(i)*step
		b := [4]byte{byte(a >> 24), byte(a >> 16), byte(a >> 8), byte(a)}
		labels := make([]string, 0, octets+1)
		for j := octets - 1; j >= 0; j-- {
			labels = append(labels, strconv.Itoa(int(b[j])))
		}
		labels = append(labels, "in-addr.arpa")
		zones = append(zones, strings.Join(labels, "."))
	}
	return zones
}
