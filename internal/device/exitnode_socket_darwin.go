package device

import (
	"net"
	"net/netip"
	"syscall"

	"golang.org/x/sys/unix"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/exitnode"
)

// macOS can have a physical IPv6 default that only works for sockets scoped
// to its interface. Use the same interface as the direct WireGuard transport.
func exitIPv6SocketControl() func(string, string, syscall.RawConn) error {
	name := conn.PreferredIPv6Interface()
	iface, err := net.InterfaceByName(name)
	if err != nil {
		return nil
	}
	return func(network, addr string, raw syscall.RawConn) error {
		if network != "tcp6" && network != "udp6" {
			return nil
		}
		dst, err := netip.ParseAddrPort(addr)
		if err != nil || !exitnode.IsInternet(dst.Addr()) {
			return nil
		}
		var sockErr error
		if err := raw.Control(func(fd uintptr) {
			sockErr = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF, iface.Index)
		}); err != nil {
			return err
		}
		return sockErr
	}
}
