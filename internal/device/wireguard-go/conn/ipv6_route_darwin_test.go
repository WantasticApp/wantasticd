//go:build darwin

package conn

import "testing"

func TestPreferredIPv6RouteSkipsTunnel(t *testing.T) {
	table := `Routing tables
Internet6:
Destination  Gateway       Flags  Netif  Expire
default      fe80::%utun8  UGcIg  utun8
default      fe80::1%en1   UGcIg  en1
default      fe80::1%en0   UGcIg  en0
`
	got := parsePreferredIPv6Interface(table, func(name string) bool { return name == "en0" || name == "en1" })
	if got != "en1" {
		t.Fatalf("preferred interface = %q, want en1", got)
	}
}
