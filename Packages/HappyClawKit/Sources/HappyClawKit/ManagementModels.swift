import Foundation

/// Lossless server-owned configuration. Unknown policy fields survive an edit.
public enum HCJSON: Codable, Sendable, Equatable, Hashable {
    case object([String: HCJSON]), array([HCJSON]), string(String), number(Double), bool(Bool), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([String: HCJSON].self) { self = .object(v) }
        else { self = .array(try c.decode([HCJSON].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public subscript(_ key: String) -> HCJSON { object[key] ?? .null }
    public var object: [String: HCJSON] { if case .object(let v) = self { v } else { [:] } }
    public var array: [HCJSON] { if case .array(let v) = self { v } else { [] } }
    public var string: String { if case .string(let v) = self { v } else { "" } }
    public var bool: Bool { if case .bool(let v) = self { v } else { false } }
    public var int: Int { if case .number(let v) = self, v.isFinite, v >= Double(Int.min), v < Double(Int.max) { Int(v) } else { 0 } }
    public static func strings(_ values: [String: String]) -> HCJSON { .object(values.mapValues(HCJSON.string)) }
}


