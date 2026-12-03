import Foundation

// Lenient JSON values. The console answers through two encoders
// (docs/native-console-plan.md §2.6): protojson (int64/uint64 as strings,
// Timestamp as RFC 3339, zero values omitted) and Go's encoding/json (int64
// as numbers, Timestamp as {"seconds","nanos"}). These types take either.

/// An int64 sent as a JSON number or a numeric string.
public struct FlexInt64: Codable, Hashable, Sendable, ExpressibleByIntegerLiteral {
    public var value: Int64

    public init(_ value: Int64) { self.value = value }
    public init(integerLiteral value: Int64) { self.value = value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Int64.self) {
            value = v
        } else if let v = try? c.decode(Double.self), v.isFinite {
            value = Int64(clamping: Int64(exactly: v.rounded()) ?? (v > 0 ? .max : .min))
        } else if let s = try? c.decode(String.self) {
            let t = s.trimmingCharacters(in: .whitespaces)
            if let v = Int64(t) {
                value = v
            } else if let v = UInt64(t) {
                value = Int64(clamping: v)
            } else if let v = Double(t), v.isFinite {
                value = Int64(exactly: v.rounded()) ?? 0
            } else {
                value = 0
            }
        } else if c.decodeNil() {
            value = 0
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not an integer")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}

/// A protobuf Timestamp as an RFC 3339 string, a `{"seconds","nanos"}`
/// object (seconds possibly a string) or a number of Unix seconds.
public struct FlexDate: Codable, Hashable, Sendable {
    public var date: Date

    public init(_ date: Date) { self.date = date }

    private struct Parts: Decodable {
        var seconds: FlexInt64?
        var nanos: FlexInt64?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            guard let d = Self.parse(s) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a timestamp: \(s)")
            }
            date = d
        } else if let parts = try? c.decode(Parts.self) {
            let seconds = Double(parts.seconds?.value ?? 0)
            let nanos = Double(parts.nanos?.value ?? 0)
            date = Date(timeIntervalSince1970: seconds + nanos / 1e9)
        } else if let n = try? c.decode(Double.self) {
            // Milliseconds when the number is too large to be seconds.
            date = Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a timestamp")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(Self.format(date))
    }

    /// RFC 3339 with or without fractional seconds.
    public static func parse(_ text: String) -> Date? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: t) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: t) { return d }
        // Nanosecond precision (protojson): trim to milliseconds.
        if let dot = t.firstIndex(of: "."), let end = t[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) {
            let digits = t[t.index(after: dot)..<end]
            if digits.count > 3 {
                let trimmed = String(t[..<t.index(dot, offsetBy: 4)]) + String(t[end...])
                return fractional.date(from: trimmed)
            }
        }
        return nil
    }

    public static func format(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }
}

extension KeyedDecodingContainer {
    /// The value at key, or `fallback` when it is missing, null or of
    /// another type. Every console model field decodes through this, so one
    /// unexpected field never fails a whole reply.
    public func lenient<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        ((try? decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
    }

    /// An optional value at key; nil when missing, null or of another type.
    public func lenient<T: Decodable>(_ key: Key) -> T? {
        (try? decodeIfPresent(T.self, forKey: key)) ?? nil
    }
}
