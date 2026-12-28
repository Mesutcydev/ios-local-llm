import Foundation

/// A `Sendable` JSON tree that preserves `Int64` vs `Double` fidelity for
/// JSON-RPC identifiers, schema constraints, and tool arguments.
public enum MCPJSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    // MARK: - Codable

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            guard doubleValue.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite floating-point number is not valid JSON"
                )
            }
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([MCPJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: MCPJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(
                    value,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "Non-finite floating-point number is not valid JSON"
                    )
                )
            }
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    // MARK: - Typed accessors

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value):
            return Int64(exactly: value)
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var arrayValue: [MCPJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: MCPJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public subscript(key: String) -> MCPJSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }

    public func stringField(_ key: String) -> String? { self[key]?.stringValue }
    public func boolField(_ key: String) -> Bool? { self[key]?.boolValue }
    public func intField(_ key: String) -> Int64? { self[key]?.intValue }
    public func doubleField(_ key: String) -> Double? { self[key]?.doubleValue }

    // MARK: - Canonical JSON encoding

    public func canonicalJSONData(prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if prettyPrinted { formatting.insert(.prettyPrinted) }
        encoder.outputFormatting = formatting
        return try encoder.encode(self)
    }

    public func canonicalJSONString(prettyPrinted: Bool = false) -> String {
        guard let data = try? canonicalJSONData(prettyPrinted: prettyPrinted) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Foundation JSON conversion

    public static func from(any value: Any?) -> MCPJSONValue {
        guard let value, !(value is NSNull) else { return .null }
        if let jsonValue = value as? MCPJSONValue { return jsonValue }
        if let string = value as? String { return .string(string) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let objCType = String(cString: number.objCType)
            if objCType == "f" || objCType == "d" {
                let d = number.doubleValue
                return d.isFinite ? .double(d) : .null
            }
            if objCType == "Q" {
                let u = number.uint64Value
                return u <= UInt64(Int64.max) ? .int(Int64(u)) : .double(Double(u))
            }
            return .int(number.int64Value)
        }
        if let bool = value as? Bool { return .bool(bool) }
        if let int = value as? Int { return .int(Int64(int)) }
        if let int64 = value as? Int64 { return .int(int64) }
        if let double = value as? Double { return double.isFinite ? .double(double) : .null }
        if let array = value as? [Any] { return .array(array.map(from(any:))) }
        if let dict = value as? [String: Any] {
            return .object(dict.mapValues(from(any:)))
        }
        return .string(String(describing: value))
    }

    public static func from(object: [String: Any]) -> MCPJSONValue {
        .object(object.mapValues(from(any:)))
    }

    public static func decodeJSON(data: Data) throws -> MCPJSONValue {
        try JSONDecoder().decode(MCPJSONValue.self, from: data)
    }

    public func toFoundationObject() -> Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .int(let value): return NSNumber(value: value)
        case .double(let value): return NSNumber(value: value)
        case .string(let value): return value
        case .array(let value): return value.map { $0.toFoundationObject() }
        case .object(let value): return value.mapValues { $0.toFoundationObject() }
        }
    }

    public func toDictionary() -> [String: Any]? {
        guard case .object(let dict) = self else { return nil }
        return dict.mapValues { $0.toFoundationObject() }
    }

    // MARK: - Encodable / Decodable conversion helpers

    public static func encodeValue<T: Encodable>(_ value: T) throws -> MCPJSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(MCPJSONValue.self, from: data)
    }

    public func decodeValue<T: Decodable>(_ type: T.Type) throws -> T {
        let data = try JSONEncoder().encode(self)
        return try JSONDecoder().decode(T.self, from: data)
    }
}
