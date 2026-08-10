import Foundation

/// One turn of the conversation as it goes over the wire.
///
/// `content` is always an array of blocks, never a bare string — one shape to
/// handle everywhere, and always legal.
public struct WireMessage: Codable, Sendable, Hashable {
    public enum Role: String, Codable, Sendable {
        case user
        case assistant
    }

    public var role: Role
    public var content: [JSONValue]

    public init(role: Role, content: [JSONValue]) {
        self.role = role
        self.content = content
    }

    public static func user(text: String) -> WireMessage {
        WireMessage(role: .user, content: [["type": "text", "text": .string(text)]])
    }

    public static func assistant(content: [JSONValue]) -> WireMessage {
        WireMessage(role: .assistant, content: content)
    }

    public var json: JSONValue {
        ["role": .string(role.rawValue), "content": .array(content)]
    }
}

/// Why the model stopped generating.
public enum StopReason: Sendable, Hashable {
    case endTurn
    case toolUse
    case maxTokens
    case stopSequence
    /// A server-side tool hit its internal iteration limit. Re-send to resume.
    case pauseTurn
    /// Safety classifiers declined. `content` may be empty or partial.
    case refusal
    case contextWindowExceeded
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "end_turn": self = .endTurn
        case "tool_use": self = .toolUse
        case "max_tokens": self = .maxTokens
        case "stop_sequence": self = .stopSequence
        case "pause_turn": self = .pauseTurn
        case "refusal": self = .refusal
        case "model_context_window_exceeded": self = .contextWindowExceeded
        default: self = .unknown(rawValue)
        }
    }
}

/// Everything needed to build one `POST /v1/messages` body.
public struct MessagesRequestSpec: Sendable {
    public var model: AnthropicModel
    public var maxTokens: Int
    /// System prompt blocks. The last one normally carries a cache breakpoint.
    public var system: [JSONValue]
    public var messages: [WireMessage]
    /// Client tool definitions plus any server tool declarations.
    public var tools: [JSONValue]
    public var effort: Effort
    public var thinking: ThinkingConfig
    /// Server-side compaction, so long mobile sessions survive the context window.
    public var enableCompaction: Bool
    /// Re-serve a safety-classifier decline on a fallback model instead of
    /// dead-ending the run.
    public var enableFallbacks: Bool

    public init(
        model: AnthropicModel,
        maxTokens: Int,
        system: [JSONValue] = [],
        messages: [WireMessage],
        tools: [JSONValue] = [],
        effort: Effort = .high,
        thinking: ThinkingConfig = .adaptive(summarized: true),
        enableCompaction: Bool = true,
        enableFallbacks: Bool = true
    ) {
        self.model = model
        self.maxTokens = maxTokens
        self.system = system
        self.messages = messages
        self.tools = tools
        self.effort = effort
        self.thinking = thinking
        self.enableCompaction = enableCompaction
        self.enableFallbacks = enableFallbacks
    }

    /// Beta features this request opts into, as `anthropic-beta` header values.
    var betaFlags: [String] {
        var flags: [String] = []
        if enableCompaction { flags.append("compact-2026-01-12") }
        // The `"default"` scalar form of `fallbacks` is gated on the -07-01
        // header; the older array form uses -06-01 and the two are not
        // interchangeable.
        if enableFallbacks { flags.append("server-side-fallback-2026-07-01") }
        return flags
    }

    func validated() throws -> MessagesRequestSpec {
        if case .disabled = thinking, !effort.allowsDisabledThinking {
            throw AnthropicError.invalidConfiguration(
                "Thinking can only be disabled at effort 'high' or lower (got '\(effort.rawValue)')."
            )
        }
        guard !messages.isEmpty else {
            throw AnthropicError.invalidConfiguration("A request needs at least one message.")
        }
        guard messages.first?.role == .user else {
            throw AnthropicError.invalidConfiguration("The first message must be from the user.")
        }
        var copy = self
        copy.maxTokens = min(max(maxTokens, 1024), model.maxOutputTokens)
        return copy
    }

    /// Builds the JSON body.
    ///
    /// Deliberately absent: `temperature`, `top_p`, `top_k` (removed on Opus 5 —
    /// sending any of them is a 400) and assistant prefill (also a 400).
    func makeBody(streaming: Bool) -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(model.id),
            "max_tokens": .int(maxTokens),
            "messages": .array(messages.map(\.json)),
            "output_config": ["effort": .string(effort.rawValue)],
            "thinking": thinking.json,
        ]
        if streaming {
            body["stream"] = true
        }
        if !system.isEmpty {
            body["system"] = .array(system)
        }
        if !tools.isEmpty {
            body["tools"] = .array(tools)
        }
        if enableCompaction {
            body["context_management"] = ["edits": [["type": "compact_20260112"]]]
        }
        if enableFallbacks {
            body["fallbacks"] = "default"
        }
        return .object(body)
    }

    /// The `count_tokens` endpoint accepts only the prompt-shaping fields.
    func makeTokenCountBody() -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(model.id),
            "messages": .array(messages.map(\.json)),
        ]
        if !system.isEmpty { body["system"] = .array(system) }
        if !tools.isEmpty { body["tools"] = .array(tools) }
        return .object(body)
    }
}
