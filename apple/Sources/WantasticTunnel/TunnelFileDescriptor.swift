import Darwin

/// Finds the utun file descriptor NetworkExtension opened for this provider,
/// the way WireGuardKit does: the process holds it as a `PF_SYSTEM` kernel
/// control socket whose interface name (`UTUN_OPT_IFNAME`) starts with "utun".
public enum TunnelFileDescriptor {
    // From <sys/sys_domain.h> and <net/if_utun.h>, which the iOS SDK does
    // not ship.
    private static let sysprotoControl: Int32 = 2
    private static let utunOptIfname: Int32 = 2

    /// The first utun fd in `range`, nil if there is none (outside a
    /// running packet tunnel, or before NetworkExtension created it).
    public static func find(in range: ClosedRange<Int32> = 0...1024) -> Int32? {
        range.first { interfaceName(of: $0)?.hasPrefix("utun") == true }
    }

    /// The interface name of a kernel control socket, nil for any other fd.
    static func interfaceName(of fd: Int32) -> String? {
        var addr = sockaddr_storage()
        var addrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let peer = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &addrLen) }
        }
        guard peer == 0, addr.ss_family == sa_family_t(AF_SYSTEM) else { return nil }

        var name = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        var nameLen = socklen_t(name.count)
        guard getsockopt(fd, sysprotoControl, utunOptIfname, &name, &nameLen) == 0 else { return nil }
        return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
