import Foundation

/// Places `cache_control` breakpoints so an agent run re-reads its prefix
/// instead of re-paying for it.
///
/// Caching is a *prefix match*: the request renders as tools → system →
/// messages, and any byte that changes invalidates everything after it. Two
/// consequences shape this file:
///
///  1. The system prompt must be byte-stable. Nothing built here may embed a
///     timestamp, a session id, or anything else that varies per request —
///     see `SystemPromptBuilder`, which is careful about this.
///  2. Breakpoints go on **user** messages only. `cache_control` is not valid on
///     `thinking` blocks, and an assistant turn frequently ends with one; user
///     turns contain only `text` and `tool_result` blocks, both of which accept
///     it. Assistant turns are still cached — they sit inside the prefix — they
///     just aren't where the marker goes.
public enum PromptCache {
    /// The API allows at most 4 breakpoints per request. One goes on the system
    /// prompt, leaving room for a rolling pair over the conversation.
    static let messageBreakpointLimit = 2

    private static let ephemeral: JSONValue = ["type": "ephemeral"]

    /// Block types that accept `cache_control`.
    private static let markableTypes: Set<String> = [
        "text", "image", "tool_use", "tool_result", "document",
    ]

    public static func marked(_ block: JSONValue) -> JSONValue {
        var copy = block
        copy.setValue(ephemeral, forKey: "cache_control")
        return copy
    }

    /// Marks the final system block, caching tools and system together — tools
    /// render first, so one breakpoint at the end of system covers both.
    public static func applyingBreakpoint(toSystem system: [JSONValue]) -> [JSONValue] {
        guard !system.isEmpty else { return system }
        var blocks = system
        blocks[blocks.count - 1] = marked(blocks[blocks.count - 1])
        return blocks
    }

    /// Marks the last markable block of the two most recent user messages.
    ///
    /// The newest marker caches everything up to right now; the older one is
    /// what the *next* request will read from, so hits accrue as the
    /// conversation grows instead of only after it stops changing.
    public static func applyingBreakpoints(to messages: [WireMessage]) -> [WireMessage] {
        var result = messages
        var remaining = messageBreakpointLimit

        for index in stride(from: result.count - 1, through: 0, by: -1) where remaining > 0 {
            guard result[index].role == .user else { continue }
            guard let blockIndex = lastMarkableBlockIndex(in: result[index].content) else { continue }
            result[index].content[blockIndex] = marked(result[index].content[blockIndex])
            remaining -= 1
        }
        return result
    }

    private static func lastMarkableBlockIndex(in blocks: [JSONValue]) -> Int? {
        for index in stride(from: blocks.count - 1, through: 0, by: -1) {
            let type = blocks[index]["type"]?.stringValue ?? ""
            if markableTypes.contains(type) { return index }
        }
        return nil
    }
}
