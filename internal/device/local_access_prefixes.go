package device

import (
	"fmt"
	"net/netip"
)

// parsePrefixes parses the local-access routes and sources handed to the
// userspace forwarder (Windows, and macOS in embedded mode).
func parsePrefixes(list []string) ([]netip.Prefix, error) {
	out := make([]netip.Prefix, 0, len(list))
	for _, s := range list {
		p, err := netip.ParsePrefix(s)
		if err != nil {
			return nil, fmt.Errorf("local access route %q: %w", s, err)
		}
		out = append(out, p.Masked())
	}
	return out, nil
}
