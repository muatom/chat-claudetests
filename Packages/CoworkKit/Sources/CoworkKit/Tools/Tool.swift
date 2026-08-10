import Foundation

/// What a tool needs in order to run.
public struct ToolContext: Sendable {
    /// The sandbox gate. Tools must route every model-supplied path through this.
    public let workspace: WorkspacePath
    public let skills: SkillCatalog
    public let javascriptTimeout: TimeInterval

    public init(workspace: WorkspacePath, skills: SkillCatalog, javascriptTimeout: TimeInterval = 10) {
        self.workspace = workspace
        self.skills = skills
        self.javascriptTimeout = javascriptTimeout
    }
}

/// What a tool hands back to the model.
public struct ToolOutput: Sendable, Hashable {
    public var text: String
    public var isError: Bool

    public init(_ text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }

    public static func failure(_ text: String) -> ToolOutput {
        ToolOutput(text, isError: true)
    }
}

/// A capability the model can invoke, executed on this device.
public protocol Tool: Sendable {
    var name: String { get }
    /// Says *when* to reach for the tool, not just what it does — trigger
    /// conditions in the description measurably improve tool selection.
    var description: String { get }
    var inputSchema: JSONValue { get }
    /// Read-only tools are safe to run concurrently and default to auto-approval.
    var isReadOnly: Bool { get }
    var defaultPolicy: PermissionPolicy { get }
    /// One line describing this specific invocation, for the approval card.
    func approvalSummary(for input: JSONValue) -> String
    func execute(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput
}

extension Tool {
    /// Anything that only reads is allowed by default; anything that changes the
    /// device asks first.
    public var defaultPolicy: PermissionPolicy { isReadOnly ? .allow : .ask }

    public func approvalSummary(for input: JSONValue) -> String {
        if let path = input["path"]?.stringValue { return "\(name) — \(path)" }
        return name
    }

    /// The `tools` array entry sent to the API.
    public var definition: JSONValue {
        [
            "name": .string(name),
            "description": .string(description),
            "input_schema": inputSchema,
        ]
    }
}

// MARK: - Input parsing

public enum ToolInputError: Error, LocalizedError, Equatable {
    case missingParameter(String)
    case wrongType(parameter: String, expected: String)
    case invalidValue(parameter: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .missingParameter(let name):
            return "Missing required parameter '\(name)'."
        case .wrongType(let parameter, let expected):
            return "Parameter '\(parameter)' must be \(expected)."
        case .invalidValue(let parameter, let reason):
            return "Parameter '\(parameter)' is invalid: \(reason)"
        }
    }
}

extension JSONValue {
    public func requiredString(_ key: String) throws -> String {
        guard let value = self[key] else { throw ToolInputError.missingParameter(key) }
        guard let string = value.stringValue else {
            throw ToolInputError.wrongType(parameter: key, expected: "a string")
        }
        return string
    }

    public func optionalString(_ key: String) -> String? {
        self[key]?.stringValue
    }

    public func optionalInt(_ key: String) -> Int? {
        self[key]?.intValue
    }

    public func optionalBool(_ key: String, default fallback: Bool) -> Bool {
        self[key]?.boolValue ?? fallback
    }
}

// MARK: - Schema shorthand

public enum Schema {
    public static func object(
        properties: [String: JSONValue],
        required: [String] = []
    ) -> JSONValue {
        [
            "type": "object",
            "properties": .object(properties),
            "required": .array(required.map { .string($0) }),
            "additionalProperties": false,
        ]
    }

    public static func string(_ description: String) -> JSONValue {
        ["type": "string", "description": .string(description)]
    }

    public static func integer(_ description: String) -> JSONValue {
        ["type": "integer", "description": .string(description)]
    }

    public static func boolean(_ description: String) -> JSONValue {
        ["type": "boolean", "description": .string(description)]
    }
}
