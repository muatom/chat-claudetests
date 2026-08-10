import Foundation

/// A semantic event lifted out of the raw SSE frames.
public enum StreamEvent: Sendable {
    case messageStart(id: String?, model: String?)
    /// A new content block opened. The payload is the block as the server sent
    /// it — already complete for block types that arrive in one piece, such as
    /// `web_search_tool_result`.
    case blockStart(index: Int, block: JSONValue)
    case textDelta(index: Int, text: String)
    case thinkingDelta(index: Int, text: String)
    /// Tool input arrives as partial JSON fragments; this reports progress only.
    /// The parsed input lands on the block at `blockStop`.
    case inputJSONDelta(index: Int, fragment: String)
    /// A block finished. The payload is the fully assembled block.
    case blockStop(index: Int, block: JSONValue)
    case messageDelta(stopReason: String?)
    /// Terminal event: the whole assistant turn, ready to append to history.
    case completed(StreamedMessage)
    case ping
}

/// A finished assistant turn.
public struct StreamedMessage: Sendable, Hashable {
    public var id: String?
    public var model: String?
    /// The content blocks, verbatim, ready to echo back to the API.
    public var content: [JSONValue]
    public var stopReason: String?
    public var usage: Usage

    public init(
        id: String? = nil,
        model: String? = nil,
        content: [JSONValue] = [],
        stopReason: String? = nil,
        usage: Usage = Usage()
    ) {
        self.id = id
        self.model = model
        self.content = content
        self.stopReason = stopReason
        self.usage = usage
    }

    /// The `tool_use` blocks the agent loop needs to execute.
    public var toolUses: [ToolUseRequest] {
        content.compactMap(ToolUseRequest.init(block:))
    }

    /// Concatenated visible text, for notifications and session previews.
    public var plainText: String {
        content
            .filter { $0["type"]?.stringValue == "text" }
            .compactMap { $0["text"]?.stringValue }
            .joined()
    }
}

/// A single client-side tool invocation requested by the model.
public struct ToolUseRequest: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let input: JSONValue

    public init?(block: JSONValue) {
        // Only client-executed `tool_use` blocks. `server_tool_use` (web search
        // and fetch) runs on Anthropic's side and must never be executed here.
        guard block["type"]?.stringValue == "tool_use",
              let id = block["id"]?.stringValue,
              let name = block["name"]?.stringValue
        else { return nil }
        self.id = id
        self.name = name
        self.input = block["input"] ?? .object([:])
    }
}

/// Assembles a complete assistant turn from a stream of SSE frames.
///
/// The assembled blocks are kept as raw `JSONValue` throughout, so unfamiliar
/// block types survive untouched and can be echoed back to the API — see the
/// note on `JSONValue`.
public struct MessageStreamDecoder: Sendable {
    private var blocks: [Int: JSONValue] = [:]
    /// Buffers `input_json_delta` fragments per block index until the block
    /// closes, at which point the whole string is parsed in one go.
    private var partialToolInput: [Int: String] = [:]

    public private(set) var messageID: String?
    public private(set) var model: String?
    public private(set) var stopReason: String?
    public private(set) var usage = Usage()

    public init() {}

    /// Content blocks in index order.
    public var content: [JSONValue] {
        blocks.keys.sorted().compactMap { blocks[$0] }
    }

    public var message: StreamedMessage {
        StreamedMessage(
            id: messageID,
            model: model,
            content: content,
            stopReason: stopReason,
            usage: usage
        )
    }

    /// Consumes one SSE frame, returning the semantic event it maps to.
    ///
    /// Throws on an `error` frame, and on a tool input that never parses — a
    /// truncated `input_json_delta` would otherwise produce a tool call with
    /// silently empty arguments, which is worse than a visible failure.
    public mutating func consume(_ frame: SSEMessage) throws -> StreamEvent? {
        guard let payload = try? JSONValue.decode(from: frame.data) else {
            // A frame we can't parse at all. `event: ping` sometimes carries a
            // non-JSON body; ignore rather than abort the run.
            return frame.event == "ping" ? .ping : nil
        }

        // The `type` inside the data is authoritative; the `event:` line
        // duplicates it.
        let type = payload["type"]?.stringValue ?? frame.event ?? ""

        switch type {
        case "message_start":
            let message = payload["message"]
            messageID = message?["id"]?.stringValue
            model = message?["model"]?.stringValue
            if let usageValue = message?["usage"] {
                usage = usage.merging(Self.decodeUsage(usageValue))
            }
            return .messageStart(id: messageID, model: model)

        case "content_block_start":
            guard let index = payload["index"]?.intValue,
                  let block = payload["content_block"]
            else { return nil }
            blocks[index] = block
            partialToolInput[index] = ""
            return .blockStart(index: index, block: block)

        case "content_block_delta":
            guard let index = payload["index"]?.intValue,
                  let delta = payload["delta"]
            else { return nil }
            return applyDelta(delta, at: index)

        case "content_block_stop":
            guard let index = payload["index"]?.intValue else { return nil }
            try finalizeBlock(at: index)
            return .blockStop(index: index, block: blocks[index] ?? .null)

        case "message_delta":
            if let reason = payload["delta"]?["stop_reason"]?.stringValue {
                stopReason = reason
            }
            if let usageValue = payload["usage"] {
                usage = usage.merging(Self.decodeUsage(usageValue))
            }
            return .messageDelta(stopReason: stopReason)

        case "message_stop":
            return .completed(message)

        case "ping":
            return .ping

        case "error":
            let error = payload["error"]
            throw AnthropicError.streamError(
                type: error?["type"]?.stringValue ?? "unknown",
                message: error?["message"]?.stringValue ?? "The stream reported an error."
            )

        default:
            // Forward-compatible: an event type we don't know about is skipped
            // rather than treated as a failure.
            return nil
        }
    }

    private mutating func applyDelta(_ delta: JSONValue, at index: Int) -> StreamEvent? {
        guard var block = blocks[index] else { return nil }
        let deltaType = delta["type"]?.stringValue ?? ""

        switch deltaType {
        case "text_delta":
            let text = delta["text"]?.stringValue ?? ""
            block.appendString(text, forKey: "text")
            blocks[index] = block
            return .textDelta(index: index, text: text)

        case "thinking_delta":
            let text = delta["thinking"]?.stringValue ?? ""
            block.appendString(text, forKey: "thinking")
            blocks[index] = block
            return .thinkingDelta(index: index, text: text)

        case "signature_delta":
            // The signature must survive back to the API byte-for-byte, so it
            // is appended exactly as received and never re-derived.
            block.appendString(delta["signature"]?.stringValue ?? "", forKey: "signature")
            blocks[index] = block
            return nil

        case "input_json_delta":
            let fragment = delta["partial_json"]?.stringValue ?? ""
            partialToolInput[index, default: ""] += fragment
            return .inputJSONDelta(index: index, fragment: fragment)

        case "citations_delta":
            if let citation = delta["citation"] {
                block.appendToArray(citation, forKey: "citations")
                blocks[index] = block
            }
            return nil

        default:
            return nil
        }
    }

    private mutating func finalizeBlock(at index: Int) throws {
        guard var block = blocks[index] else { return }
        defer { partialToolInput[index] = nil }

        let buffered = partialToolInput[index] ?? ""
        // An empty buffer means the block carried no streamed input — either it
        // is not a tool call, or the tool takes no arguments and the `input`
        // from `content_block_start` (`{}`) is already correct.
        guard !buffered.isEmpty else { return }

        guard let parsed = try? JSONValue.decode(from: buffered) else {
            let name = block["name"]?.stringValue ?? "unknown"
            throw AnthropicError.decoding(
                "Tool input for '\(name)' arrived incomplete and could not be parsed."
            )
        }
        block.setValue(parsed, forKey: "input")
        blocks[index] = block
    }

    private static func decodeUsage(_ value: JSONValue) -> Usage {
        guard let data = try? value.encoded(),
              let usage = try? JSONDecoder().decode(Usage.self, from: data)
        else { return Usage() }
        return usage
    }
}
