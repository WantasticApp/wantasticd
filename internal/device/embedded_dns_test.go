package device

import (
	"net/netip"
	"slices"
	"testing"
)

func TestSplitTenantDNS(t *testing.T) {
	servers := []netip.Addr{netip.MustParseAddr("10.99.0.1"), netip.MustParseAddr("1.1.1.1")}
	kept, domains := splitTenantDNS(servers, []string{"10.99.0.0/24"})
	if !slices.Equal(kept, []string{"10.99.0.1"}) {
		t.Fatalf("servers = %v; the public fallback must not get the account's names", kept)
	}
	if !slices.Equal(domains, []string{"wantastic.internal", "0.99.10.in-addr.arpa"}) {
		t.Fatalf("match domains = %v", domains)
	}
	for _, d := range domains {
		if d == "" {
			t.Fatal("an empty match domain sends every query to the hub")
		}
	}

	// No tenant resolver: no DNS settings at all.
	if kept, domains := splitTenantDNS([]netip.Addr{netip.MustParseAddr("1.1.1.1")}, []string{"10.99.0.0/24"}); len(kept) != 0 || len(domains) != 0 {
		t.Fatalf("public-only DNS = %v %v, want none", kept, domains)
	}
	// A default route is not a tenant prefix.
	if kept, _ := splitTenantDNS(servers, []string{"0.0.0.0/0"}); len(kept) != 0 {
		t.Fatalf("default route kept %v", kept)
	}
}

func TestReverseZones(t *testing.T) {
	for _, tc := range []struct {
		prefix string
		want   []string
	}{
		{"10.99.0.0/24", []string{"0.99.10.in-addr.arpa"}},
		{"10.0.0.0/8", []string{"10.in-addr.arpa"}},
		{"10.99.4.0/22", []string{"4.99.10.in-addr.arpa", "5.99.10.in-addr.arpa", "6.99.10.in-addr.arpa", "7.99.10.in-addr.arpa"}},
		{"10.99.0.7/32", []string{"0.99.10.in-addr.arpa"}},
		{"10.6.85.96/27", []string{"85.6.10.in-addr.arpa"}},
		{"fd00::/64", nil},
	} {
		got := reverseZones(netip.MustParsePrefix(tc.prefix))
		if !slices.Equal(got, tc.want) {
			t.Errorf("reverseZones(%s) = %v, want %v", tc.prefix, got, tc.want)
		}
	}
	if n := len(reverseZones(netip.MustParsePrefix("100.64.0.0/10"))); n != 64 {
		t.Errorf("a /10 gives %d zones, want 64", n)
	}
	if z := reverseZones(netip.MustParsePrefix("0.0.0.0/0")); z != nil {
		t.Errorf("the default route gives %v", z)
	}
	if n := len(reverseZones(netip.MustParsePrefix("100.0.0.0/15"))); n != 2 {
		t.Errorf("a /15 gives %d zones, want 2", n)
	}
}
