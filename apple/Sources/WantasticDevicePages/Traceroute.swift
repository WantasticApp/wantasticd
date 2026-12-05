import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Traceroute from this Mac (MAC_MAIN_WINDOW.md section 6.2): ICMP echo
/// with a rising TTL over a non-privileged ICMP datagram socket, 3 probes a
/// hop, 30 hops at most, 1 s a probe. Started only by a click; Stop ends it.
public struct TraceHop: Sendable, Equatable, Identifiable {
    public var id: Int { ttl }
    public var ttl: Int
    /// The replying router (or the target), nil when no probe was answered.
    public var address: String?
    /// One entry per probe: the round trip in ms, or nil (no answer, "*").
    public var rtts: [Double?]
    /// The target itself answered: the trace is done.
    public var reachedTarget: Bool

    public init(ttl: Int, address: String?, rtts: [Double?], reachedTarget: Bool) {
        self.ttl = ttl
        self.address = address
        self.rtts = rtts
        self.reachedTarget = reachedTarget
    }

    /// "1.2 ms  1.1 ms  *".
    public var rttText: String {
        rtts.map { $0.map { String(format: "%.1f ms", $0) } ?? "*" }.joined(separator: "  ")
    }
}

public enum TraceError: Error, Equatable, Sendable {
    /// The address is not an IPv4 address.
    case unsupportedAddress
    /// The ICMP socket could not be opened (errno), e.g. blocked by the sandbox.
    case socket(Int32)
}

/// What one ICMP packet says, for matching it to a probe.
public struct ICMPReply: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case echoReply, timeExceeded, unreachable }
    public var kind: Kind
    public var sequence: UInt16
}

public enum Traceroute {
    public static let maxHops = 30
    public static let probesPerHop = 3
    public static let probeTimeout: TimeInterval = 1.0

    /// Parses a received ICMP packet (with or without the leading IPv4
    /// header, which Darwin includes on ICMP datagram sockets). For
    /// time-exceeded and unreachable, the sequence is the one quoted from
    /// our original echo request.
    public static func parse(_ bytes: [UInt8]) -> ICMPReply? {
        var icmp = 0
        if let first = bytes.first, first >> 4 == 4 {
            icmp = Int(first & 0x0F) * 4
        }
        guard bytes.count >= icmp + 8 else { return nil }
        let type = bytes[icmp]
        switch type {
        case 0:
            return ICMPReply(kind: .echoReply, sequence: UInt16(bytes[icmp + 6]) << 8 | UInt16(bytes[icmp + 7]))
        case 11, 3:
            let inner = icmp + 8
            guard bytes.count >= inner + 20, bytes[inner] >> 4 == 4 else { return nil }
            let innerICMP = inner + Int(bytes[inner] & 0x0F) * 4
            guard bytes.count >= innerICMP + 8, bytes[innerICMP] == 8 else { return nil }
            let seq = UInt16(bytes[innerICMP + 6]) << 8 | UInt16(bytes[innerICMP + 7])
            return ICMPReply(kind: type == 11 ? .timeExceeded : .unreachable, sequence: seq)
        default:
            return nil
        }
    }

    /// An ICMP echo request with its checksum.
    public static func echoRequest(sequence: UInt16, identifier: UInt16 = 0x5754) -> [UInt8] {
        var packet: [UInt8] = [8, 0, 0, 0,
                               UInt8(identifier >> 8), UInt8(identifier & 0xFF),
                               UInt8(sequence >> 8), UInt8(sequence & 0xFF)]
        packet += Array("wantastic-trace".utf8)
        let sum = checksum(packet)
        packet[2] = UInt8(sum >> 8)
        packet[3] = UInt8(sum & 0xFF)
        return packet
    }

    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum += UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count { sum += UInt32(bytes[i]) << 8 }
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        return ~UInt16(sum)
    }

    /// Runs the trace, one hop at a time. Cancel the consuming task to stop.
    public static func run(to address: String) -> AsyncThrowingStream<TraceHop, Error> {
        AsyncThrowingStream { continuation in
            let cancelled = CancelFlag()
            let worker = Thread {
                do {
                    try trace(address, cancelled: cancelled) { hop in
                        continuation.yield(hop)
                        return !cancelled.isSet
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            worker.name = "app.wantastic.traceroute"
            continuation.onTermination = { _ in cancelled.set() }
            worker.start()
        }
    }

    /// The blocking trace; `emit` returns false to stop.
    static func trace(_ address: String, cancelled: CancelFlag, emit: (TraceHop) -> Bool) throws {
        #if canImport(Darwin)
        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        let host = LaunchTargets.bareAddress(address)
        guard inet_pton(AF_INET, host, &dest.sin_addr) == 1 else { throw TraceError.unsupportedAddress }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { throw TraceError.socket(errno) }
        defer { close(fd) }
        var sequence: UInt16 = UInt16.random(in: 1000...30000)
        for ttl in 1...maxHops {
            var value = Int32(ttl)
            setsockopt(fd, IPPROTO_IP, IP_TTL, &value, socklen_t(MemoryLayout<Int32>.size))
            var rtts: [Double?] = []
            var hopAddress: String?
            var reached = false
            for _ in 0..<probesPerHop {
                sequence &+= 1
                let packet = echoRequest(sequence: sequence)
                let sent = Date()
                let n = packet.withUnsafeBytes { buf in
                    withUnsafePointer(to: &dest) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if n < 0 {
                    rtts.append(nil)
                    continue
                }
                var answered: Double?
                while answered == nil {
                    let left = probeTimeout - Date().timeIntervalSince(sent)
                    if left <= 0 { break }
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&pfd, 1, Int32(left * 1000))
                    if ready <= 0 { break }
                    var buffer = [UInt8](repeating: 0, count: 1500)
                    var from = sockaddr_in()
                    var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let got = buffer.withUnsafeMutableBytes { buf in
                        withUnsafeMutablePointer(to: &from) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                recvfrom(fd, buf.baseAddress, buf.count, 0, $0, &fromLen)
                            }
                        }
                    }
                    guard got > 0, let reply = parse(Array(buffer.prefix(got))), reply.sequence == sequence else { continue }
                    answered = Date().timeIntervalSince(sent) * 1000
                    var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    inet_ntop(AF_INET, &from.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
                    hopAddress = String(cString: text)
                    if reply.kind == .echoReply || reply.kind == .unreachable { reached = true }
                }
                rtts.append(answered)
                if cancelled.isSet { return }
            }
            let hop = TraceHop(ttl: ttl, address: hopAddress, rtts: rtts, reachedTarget: reached)
            if !emit(hop) || reached { return }
        }
        #else
        throw TraceError.unsupportedAddress
        #endif
    }
}

/// A stop flag shared with the trace thread.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Ping statistics (iOS section 5.3 mini tiles): min/avg/max/loss/jitter.
public struct PingStats: Sendable, Equatable {
    public var sent: Int
    public var received: Int
    public var minMs: Double?
    public var avgMs: Double?
    public var maxMs: Double?
    /// The mean difference between consecutive replies.
    public var jitterMs: Double?

    public var lossPercent: Double { sent > 0 ? Double(sent - received) / Double(sent) * 100 : 0 }

    public init(sent: Int, received: Int, minMs: Double? = nil, avgMs: Double? = nil, maxMs: Double? = nil,
                jitterMs: Double? = nil) {
        self.sent = sent
        self.received = received
        self.minMs = minMs
        self.avgMs = avgMs
        self.maxMs = maxMs
        self.jitterMs = jitterMs
    }

    /// From one entry per probe (nil: no reply).
    public static func from(_ rtts: [Double?]) -> PingStats {
        let ok = rtts.compactMap { $0 }
        var stats = PingStats(sent: rtts.count, received: ok.count)
        guard !ok.isEmpty else { return stats }
        stats.minMs = ok.min()
        stats.maxMs = ok.max()
        stats.avgMs = ok.reduce(0, +) / Double(ok.count)
        if ok.count > 1 {
            let diffs = zip(ok.dropFirst(), ok).map { abs($0 - $1) }
            stats.jitterMs = diffs.reduce(0, +) / Double(diffs.count)
        }
        return stats
    }
}
