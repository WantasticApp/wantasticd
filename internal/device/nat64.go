package device

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"time"

	"wantastic-agent/internal/platform/sockprotect"
)

// NAT64 (App Store guideline 2.5.5, IPv6-only networks): the hub endpoint
// in the configuration is an IPv4 literal. On a NAT64/DNS64 network (Apple's
// review network, many mobile carriers) the device has no IPv4 route, and a
// literal never passes through the resolver that would synthesize an IPv6
// address for it. Before dialing, an embedded engine with no IPv4 route
// discovers the network's NAT64 prefix the RFC 7050 way (the AAAA records
// of ipv4only.arpa, whose only A records are the well-known 192.0.0.170
// and 192.0.0.171) and dials the hub at the synthesized address (RFC 6052).
// With an IPv4 route, a hostname endpoint, no DNS64, or in the daemon the
// configured endpoint is used unchanged.

// ipv4OnlyARPA is the RFC 7050 name whose A records are the well-known
// addresses below; a DNS64 resolver synthesizes AAAA records for it.
const ipv4OnlyARPA = "ipv4only.arpa"

var (
	wellKnownIPv4Only = [2]netip.Addr{netip.MustParseAddr("192.0.0.170"), netip.MustParseAddr("192.0.0.171")}

	// nat64LookupIPv6 asks the system resolver of the underlying network
	// for AAAA records (DNS64 answers there). The tunnel's DNS settings
	// match only the account's names, so ipv4only.arpa never goes to the
	// hub. Tests replace it.
	nat64LookupIPv6 = func(ctx context.Context, host string) ([]netip.Addr, error) {
		return net.DefaultResolver.LookupNetIP(ctx, "ip6", host)
	}
	// nat64HasIPv4Route reports whether an IPv4 destination is routable: a
	// UDP connect sends nothing and fails at once without a route. Tests
	// replace it.
	nat64HasIPv4Route = func(dst netip.AddrPort) bool {
		c, err := sockprotect.Dialer(&net.Dialer{Timeout: time.Second}).Dial("udp4", dst.String())
		if err != nil {
			return false
		}
		_ = c.Close()
		return true
	}
	// nat64Enabled reports whether hub endpoints are synthesized: in an
	// embedded engine only, so the daemon dials exactly what it is
	// configured with. Tests replace it.
	nat64Enabled = Embedded
)

// nat64Prefix is a NAT64 prefix of one of the RFC 6052 lengths.
type nat64Prefix struct {
	addr [16]byte
	bits int
}

func (p nat64Prefix) String() string {
	return netip.PrefixFrom(netip.AddrFrom16(p.addr), p.bits).String()
}

// rfc6052Offsets are the byte positions of the four IPv4 octets inside an
// IPv6 address for each prefix length; byte 8 (bits 64-71) is always zero.
var rfc6052Offsets = []struct {
	bits int
	at   [4]int
}{
	{96, [4]int{12, 13, 14, 15}},
	{64, [4]int{9, 10, 11, 12}},
	{56, [4]int{7, 9, 10, 11}},
	{48, [4]int{6, 7, 9, 10}},
	{40, [4]int{5, 6, 7, 9}},
	{32, [4]int{4, 5, 6, 7}},
}

// nat64PrefixesFrom recovers the NAT64 prefixes from the AAAA answers for
// ipv4only.arpa (RFC 7050 §3): each answer that embeds a well-known address
// at one of the RFC 6052 positions gives a prefix.
func nat64PrefixesFrom(answers []netip.Addr) []nat64Prefix {
	var out []nat64Prefix
	seen := map[nat64Prefix]bool{}
	for _, a := range answers {
		if !a.Is6() || a.Is4In6() {
			continue
		}
		b := a.As16()
		for _, o := range rfc6052Offsets {
			v4 := netip.AddrFrom4([4]byte{b[o.at[0]], b[o.at[1]], b[o.at[2]], b[o.at[3]]})
			if v4 != wellKnownIPv4Only[0] && v4 != wellKnownIPv4Only[1] {
				continue
			}
			if o.bits < 96 && b[8] != 0 {
				continue // the u-octet must be zero
			}
			var p nat64Prefix
			p.bits = o.bits
			copy(p.addr[:o.bits/8], b[:o.bits/8])
			if !seen[p] {
				seen[p] = true
				out = append(out, p)
			}
			break
		}
	}
	return out
}

// synthesize embeds an IPv4 address in a NAT64 prefix (RFC 6052 §2.2).
func (p nat64Prefix) synthesize(v4 netip.Addr) netip.Addr {
	out := p.addr
	four := v4.As4()
	for _, o := range rfc6052Offsets {
		if o.bits == p.bits {
			for i, at := range o.at {
				out[at] = four[i]
			}
			break
		}
	}
	return netip.AddrFrom16(out)
}

// discoverNAT64 returns the network's NAT64 prefix, or an error when the
// network has no DNS64.
func discoverNAT64(ctx context.Context) (nat64Prefix, error) {
	answers, err := nat64LookupIPv6(ctx, ipv4OnlyARPA)
	if err != nil {
		return nat64Prefix{}, err
	}
	prefixes := nat64PrefixesFrom(answers)
	if len(prefixes) == 0 {
		return nat64Prefix{}, errors.New("no NAT64 prefix in the DNS64 answer")
	}
	return prefixes[0], nil
}

// hubDialAddress returns the address the hub endpoint is dialed at: the
// configured one, or on an IPv6-only network with NAT64 (embedded engines
// only) the IPv6 address synthesized for an IPv4 literal.
func hubDialAddress(endpoint string, port int) string {
	if !nat64Enabled() {
		return endpoint
	}
	v4, err := netip.ParseAddr(endpoint)
	if err != nil {
		return endpoint // a hostname: the system resolver synthesizes it
	}
	v4 = v4.Unmap()
	if !v4.Is4() {
		return endpoint
	}
	if port <= 0 || port > 65535 {
		port = 51820
	}
	if nat64HasIPv4Route(netip.AddrPortFrom(v4, uint16(port))) {
		return endpoint
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	prefix, err := discoverNAT64(ctx)
	if err != nil {
		log.Printf("Hub %s: no IPv4 route and no NAT64 (%v); dialing it as configured", endpoint, err)
		return endpoint
	}
	v6 := prefix.synthesize(v4)
	log.Printf("Hub %s: IPv6-only network, dialing it through NAT64 %s at %s", endpoint, prefix, v6)
	return v6.String()
}

// refreshHubDialAddress recomputes the hub's dial address (at a tunnel
// start and after a network move) and returns it.
func (d *Device) refreshHubDialAddress() string {
	d.mu.RLock()
	endpoint, port := d.config.Server.Endpoint, d.config.Server.Port
	d.mu.RUnlock()
	addr := hubDialAddress(endpoint, port)
	d.mu.Lock()
	d.hubDial = addr
	d.mu.Unlock()
	return addr
}

// hubEndpoint is the hub address in use: the NAT64-synthesized one when
// there is one, otherwise the configured endpoint.
func (d *Device) hubEndpoint() string {
	d.mu.RLock()
	defer d.mu.RUnlock()
	return d.hubEndpointLocked()
}

func (d *Device) hubEndpointLocked() string {
	if d.hubDial != "" {
		return d.hubDial
	}
	return d.config.Server.Endpoint
}

// repointHub moves the running tunnel's hub peer to the dial address after a
// network move into or out of a NAT64 network. It reports whether the
// address changed.
func (d *Device) repointHub(wd interface{ IpcSet(string) error }) (bool, error) {
	before := d.hubEndpoint()
	after := d.refreshHubDialAddress()
	if after == before {
		return false, nil
	}
	ip, err := netip.ParseAddr(after)
	if err != nil {
		return false, nil
	}
	d.mu.RLock()
	key, port := d.config.Server.PublicKey, d.config.Server.Port
	d.mu.RUnlock()
	pubHex, err := base64ToHex(key)
	if err != nil {
		return false, err
	}
	ep := netip.AddrPortFrom(ip, uint16(port))
	if err := wd.IpcSet(fmt.Sprintf("public_key=%s\nupdate_only=true\nendpoint=%s\n", pubHex, ep)); err != nil {
		return false, fmt.Errorf("move the hub to %s: %w", ep, err)
	}
	if d.bind != nil {
		d.bind.setHub(ep)
	}
	log.Printf("Hub endpoint %s -> %s after the network change", before, after)
	return true, nil
}
