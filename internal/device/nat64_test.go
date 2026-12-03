package device

import (
	"context"
	"errors"
	"net/netip"
	"strings"
	"testing"

	"wantastic-agent/internal/config"
)

// fakeNAT64 replaces the route probe and the DNS64 resolver for one test.
func fakeNAT64(t *testing.T, embedded, v4Route bool, answer []string, lookupErr error) *int {
	t.Helper()
	lookups := 0
	oldEnabled, oldRoute, oldLookup := nat64Enabled, nat64HasIPv4Route, nat64LookupIPv6
	t.Cleanup(func() { nat64Enabled, nat64HasIPv4Route, nat64LookupIPv6 = oldEnabled, oldRoute, oldLookup })
	nat64Enabled = func() bool { return embedded }
	nat64HasIPv4Route = func(netip.AddrPort) bool { return v4Route }
	nat64LookupIPv6 = func(_ context.Context, host string) ([]netip.Addr, error) {
		lookups++
		if host != "ipv4only.arpa" {
			t.Errorf("DNS64 discovery asked for %q", host)
		}
		if lookupErr != nil {
			return nil, lookupErr
		}
		var out []netip.Addr
		for _, a := range answer {
			out = append(out, netip.MustParseAddr(a))
		}
		return out, nil
	}
	return &lookups
}

func TestNAT64PrefixDiscovery(t *testing.T) {
	hub := netip.MustParseAddr("172.239.44.171")
	for _, tc := range []struct {
		name   string
		answer string
		prefix string
		want   string
	}{
		// The well-known prefix (macOS Internet Sharing's NAT64, RFC 6052).
		{"well-known /96", "64:ff9b::c000:aa", "64:ff9b::/96", "64:ff9b::acef:2cab"},
		{"network-specific /96", "2001:db8:64::c000:ab", "2001:db8:64::/96", "2001:db8:64::acef:2cab"},
		{"/64", "2001:db8:1:2:c0:0:aa00:0", "2001:db8:1:2::/64", "2001:db8:1:2:ac:ef2c:ab00:0"},
		{"/56", "2001:db8:1:2c0:0:aa::", "2001:db8:1:200::/56", "2001:db8:1:2ac:ef:2cab::"},
		{"/48", "2001:db8:1:c000:0:aa00::", "2001:db8:1::/48", "2001:db8:1:acef:2c:ab00::"},
		{"/40", "2001:db8:1c0:0:aa::", "2001:db8:100::/40", "2001:db8:1ac:ef2c:ab::"},
		{"/32", "2001:db8:c000:aa::", "2001:db8::/32", "2001:db8:acef:2cab::"},
	} {
		prefixes := nat64PrefixesFrom([]netip.Addr{netip.MustParseAddr(tc.answer)})
		if len(prefixes) != 1 || prefixes[0].String() != tc.prefix {
			t.Errorf("%s: prefixes %v, want %s", tc.name, prefixes, tc.prefix)
			continue
		}
		if got := prefixes[0].synthesize(hub).String(); got != tc.want {
			t.Errorf("%s: synthesized %s, want %s", tc.name, got, tc.want)
		}
	}
	// Answers that embed no well-known address give no prefix.
	if p := nat64PrefixesFrom([]netip.Addr{netip.MustParseAddr("2606:4700::6810:84e5")}); len(p) != 0 {
		t.Errorf("a plain AAAA gave prefixes %v", p)
	}
}

func TestHubDialAddressNAT64(t *testing.T) {
	// IPv6-only network with DNS64: the literal is dialed through NAT64.
	lookups := fakeNAT64(t, true, false, []string{"64:ff9b::c000:aa", "64:ff9b::c000:ab"}, nil)
	if got := hubDialAddress("172.239.44.171", 51820); got != "64:ff9b::acef:2cab" {
		t.Fatalf("IPv6-only: %s", got)
	}
	if *lookups != 1 {
		t.Fatalf("lookups = %d", *lookups)
	}
}

func TestHubDialAddressUnchanged(t *testing.T) {
	for _, tc := range []struct {
		name              string
		embedded, v4Route bool
		answer            []string
		lookupErr         error
		endpoint          string
		wantLookups       int
	}{
		{"an IPv4 route", true, true, []string{"64:ff9b::c000:aa"}, nil, "172.239.44.171", 0},
		{"the daemon", false, false, []string{"64:ff9b::c000:aa"}, nil, "172.239.44.171", 0},
		{"a hostname", true, false, []string{"64:ff9b::c000:aa"}, nil, "hub.example", 0},
		{"an IPv6 endpoint", true, false, []string{"64:ff9b::c000:aa"}, nil, "2001:db8::1", 0},
		{"no DNS64", true, false, nil, errors.New("no such host"), "172.239.44.171", 1},
		{"no prefix in the answer", true, false, []string{"2001:db8::1"}, nil, "172.239.44.171", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lookups := fakeNAT64(t, tc.embedded, tc.v4Route, tc.answer, tc.lookupErr)
			if got := hubDialAddress(tc.endpoint, 51820); got != tc.endpoint {
				t.Fatalf("dial address %s, want %s", got, tc.endpoint)
			}
			if *lookups != tc.wantLookups {
				t.Fatalf("lookups = %d, want %d", *lookups, tc.wantLookups)
			}
		})
	}
}

type ipcRecorder struct{ sets []string }

func (r *ipcRecorder) IpcSet(s string) error { r.sets = append(r.sets, s); return nil }

// TestRepointHubOnNAT64Move: a move onto an IPv6-only network points the
// hub peer at the synthesized address, and the network settings exclude it
// from the tunnel; a move back restores the literal.
func TestRepointHubOnNAT64Move(t *testing.T) {
	d := &Device{config: &config.Config{Server: config.Server{
		Endpoint: "172.239.44.171", Port: 51820, PublicKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
	}}}
	fakeNAT64(t, true, true, []string{"64:ff9b::c000:aa"}, nil)
	d.refreshHubDialAddress()
	rec := &ipcRecorder{}
	if moved, err := d.repointHub(rec); err != nil || moved || len(rec.sets) != 0 {
		t.Fatalf("no move: moved=%v err=%v sets=%v", moved, err, rec.sets)
	}

	fakeNAT64(t, true, false, []string{"64:ff9b::c000:aa"}, nil)
	moved, err := d.repointHub(rec)
	if err != nil || !moved || len(rec.sets) != 1 {
		t.Fatalf("onto NAT64: moved=%v err=%v sets=%v", moved, err, rec.sets)
	}
	if !strings.Contains(rec.sets[0], "update_only=true\nendpoint=[64:ff9b::acef:2cab]:51820\n") {
		t.Fatalf("IPC = %q", rec.sets[0])
	}
	if s := d.NetworkSettings(); s.TunnelRemoteAddress != "64:ff9b::acef:2cab" {
		t.Fatalf("tunnel remote address %q", s.TunnelRemoteAddress)
	}

	fakeNAT64(t, true, true, nil, nil)
	if moved, err := d.repointHub(rec); err != nil || !moved || !strings.Contains(rec.sets[1], "endpoint=172.239.44.171:51820") {
		t.Fatalf("back to IPv4: moved=%v err=%v sets=%v", moved, err, rec.sets)
	}
}
