import Foundation

/// A lossless, `Codable` representation of arbitrary JSON.
///
/// This type is the backbone of the whole app, and the reason is worth stating
/// plainly: **assistant content blocks must round-trip back to the API byte-for-byte.**
///
/// An assistant turn can contain `thinking` blocks (carrying a `signature` the
/// server validates), `server_tool_use` / `web_search_tool_result` /
/// `web_fetch_tool_result` blocks, and `compaction` blocks. If we modelled
/// content with a closed Swift enum, every block type we forgot — or that
/// Anthropic ships next month — would be silently dropped when we echo the
/// conversation back, and the next request would fail or lose state.
///
/// So the wire format stays as JSON, and typed *view models* are parsed off it
/// purely for rendering (see `ContentBlockView`).
///
/// Integers are kept distinct from doubles so `10` never round-trips as `10.0`.
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

// MARK: - Codable

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
            return
        }
        // Order matters. Swift's JSONDecoder is strict about these conversions:
        // `true` will not decode as Int, `1` will not decode as Bool, and `1.5`
        // will not decode as Int — so the first success is the right answer.
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Value is not representable as JSON"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

// MARK: - Literal conveniences
//
// These exist so tool schemas read like JSON instead of like constructor soup:
//
//     ["type": "object", "properties": ["path": ["type": "string"]]]

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

// MARK: - Accessors

extension JSONValue {
    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value == value.rounded(): return Int(value)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// Reads a key from an object, or `nil` for any other kind of value.
    public subscript(key: String) -> JSONValue? {
        guard case .object(let dictionary) = self else { return nil }
        return dictionary[key]
    }

    /// Reads an index from an array, bounds-checked.
    public subscript(index: Int) -> JSONValue? {
        guard case .array(let elements), elements.indices.contains(index) else { return nil }
        return elements[index]
    }

    /// Sets a key on an object value. No-op if the receiver is not an object.
    public mutating func setValue(_ value: JSONValue?, forKey key: String) {
        guard case .object(var dictionary) = self else { return }
        dictionary[key] = value
        self = .object(dictionary)
    }

    /// Appends to a string value stored at `key`, creating it if absent.
    /// Used by the streaming accumulator for `text_delta` / `thinking_delta`.
    public mutating func appendString(_ suffix: String, forKey key: String) {
        guard case .object(var dictionary) = self else { return }
        let existing = dictionary[key]?.stringValue ?? ""
        dictionary[key] = .string(existing + suffix)
        self = .object(dictionary)
    }

    /// Appends to an array value stored at `key`, creating it if absent.
    /// Used by the streaming accumulator for `citations_delta`.
    public mutating func appendToArray(_ element: JSONValue, forKey key: String) {
        guard case .object(var dictionary) = self else { return }
        var existing = dictionary[key]?.arrayValue ?? []
        existing.append(element)
        dictionary[key] = .array(existing)
        self = .object(dictionary)
    }
}

// MARK: - Serialisation helpers

extension JSONValue {
    /// The shared encoder for every request body we send.
    ///
    /// `.sortedKeys` is not cosmetic — it is what makes prompt caching work.
    /// Swift dictionaries have a per-process randomised iteration order, so
    /// without sorting, the same logical system prompt would serialise to
    /// different bytes and miss the cache prefix. Sorting makes the output
    /// deterministic across runs and processes.
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    public static func decode(from data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public static func decode(from string: String) throws -> JSONValue {
        guard let data = string.data(using: .utf8) else {
            throw AnthropicError.decoding("String is not valid UTF-8")
        }
        return try decode(from: data)
    }

    public func encoded() throws -> Data {
        try JSONValue.makeEncoder().encode(self)
    }

    public func compactString() -> String {
        (try? String(decoding: encoded(), as: UTF8.self)) ?? "<unencodable>"
    }

    /// Human-readable form for tool-call inspection in the UI.
    public func prettyString() -> String {
        let encoder = JSONValue.makeEncoder()
        encoder.outputFormatting.insert(.prettyPrinted)
        guard let data = try? encoder.encode(self) else { return "<unencodable>" }
        return String(decoding: data, as: UTF8.self)
    }
}
