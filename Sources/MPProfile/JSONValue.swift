import Foundation

/// An arbitrary JSON value. Used for opaque extension data (`Profile.pluginChain`) and for
/// preserving fields written by newer schema versions so that an older app does not drop them
/// when it re-saves a profile.
public enum JSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let d = try? c.decode(Double.self) { self = .number(d); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
        if let o = try? c.decode([String: JSONValue].self) { self = .object(o); return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// Converts any `Encodable` value into a `JSONValue` (via JSON).
    public init<T: Encodable>(encoding value: T) throws {
        let data = try ProfileJSON.encoder().encode(value)
        self = try ProfileJSON.decoder().decode(JSONValue.self, from: data)
    }

    /// Decodes this value as `T` (via JSON).
    public func decode<T: Decodable>(as type: T.Type) throws -> T {
        let data = try ProfileJSON.encoder().encode(self)
        return try ProfileJSON.decoder().decode(T.self, from: data)
    }
}

/// A coding key that can represent any string; used for forward-compatible decoding.
struct AnyCodingKey: CodingKey, Hashable {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// Shared JSON encoder/decoder configuration for profile files, assignment files and
/// `.mpprofile` exports: pretty-printed, sorted keys, ISO-8601 dates with millisecond precision.
public enum ProfileJSON {
    /// Encoder used for all MonitorPower JSON files.
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, enc in
            var c = enc.singleValueContainer()
            try c.encode(isoFormatter(fractional: true).string(from: date.roundedToMilliseconds))
        }
        e.nonConformingFloatEncodingStrategy = .throw
        return e
    }

    /// Decoder used for all MonitorPower JSON files. Accepts ISO-8601 dates with or without
    /// fractional seconds, and plain numbers (seconds since 1970).
    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let c = try dec.singleValueContainer()
            if let s = try? c.decode(String.self) {
                if let date = isoFormatter(fractional: true).date(from: s) ?? isoFormatter(fractional: false).date(from: s) {
                    return date.roundedToMilliseconds
                }
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid ISO-8601 date: \(s)")
            }
            let t = try c.decode(Double.self)
            return Date(timeIntervalSince1970: t).roundedToMilliseconds
        }
        return d
    }

    static func isoFormatter(fractional: Bool) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = fractional ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return f
    }
}

extension Date {
    /// This date rounded to whole milliseconds, the precision stored in profile files.
    public var roundedToMilliseconds: Date {
        Date(timeIntervalSinceReferenceDate: (timeIntervalSinceReferenceDate * 1000).rounded() / 1000)
    }
}
