//go:build darwin

package conn

import (
	"context"
	"net"
	"os/exec"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// PreferredIPv6Interface returns the physical interface carrying macOS's
// first IPv6 default route. A dual-homed Mac can have global IPv6 addresses
// on both Ethernet and Wi-Fi while only one interface reaches remote peers.
func PreferredIPv6Interface() string {
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/usr/sbin/netstat", "-rn", "-f", "inet6").Output()
	if err != nil {
		return ""
	}
	return parsePreferredIPv6Interface(string(out), func(name string) bool {
		iface, err := net.InterfaceByName(name)
		return err == nil && iface.Flags&net.FlagUp != 0 && iface.Flags&net.FlagLoopback == 0
	})
}

func parsePreferredIPv6Interface(table string, usable func(string) bool) string {
	for _, line := range strings.Split(table, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 || fields[0] != "default" {
			continue
		}
		for _, field := range fields[3:] {
			if strings.HasPrefix(field, "utun") || strings.HasPrefix(field, "ipsec") {
				continue
			}
			if usable(field) {
				return field
			}
		}
	}
	return ""
}

func bindPreferredIPv6Interface(udp *net.UDPConn) {
	name := PreferredIPv6Interface()
	if name == "" {
		return
	}
	iface, err := net.InterfaceByName(name)
	if err != nil {
		return
	}
	raw, err := udp.SyscallConn()
	if err != nil {
		return
	}
	// The IPv6 socket stays bound to its UDP port; this only selects the
	// working interface for outbound packets and inbound replies.
	_ = raw.Control(func(fd uintptr) {
		_ = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF, iface.Index)
	})
}
