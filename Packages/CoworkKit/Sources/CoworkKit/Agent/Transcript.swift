import Foundation

public struct ToolResultView: Sendable, Hashable {
    public var text: String
    public var isError: Bool

    public init(text: String, isError: Bool) {
        self.text = text
        self.isError = isError
    }
}

public struct WebResultLink: Sendable, Hashable, Identifiable {
    public var id: String { url }
    public var title: String
    public var url: String
}

/// One renderable row of the conversation.
public enum TranscriptItem: Sendable, Identifiable {
    case userText(id: String, text: String)
    case assistantText(id: String, text: String)
    case thinking(id: String, text: String)
    case toolCall(id: String, callID: String, name: String, input: JSONValue, result: ToolResultView?)
    case webSearch(id: String, query: String)
    case webFetch(id: String, url: String)
    case webResults(id: String, links: [WebResultLink])
    case notice(SessionNotice)

    public var id: String {
        switch self {
        case .userText(let id, _),
             .assistantText(let id, _),
             .thinking(let id, _),
             .webSearch(let id, _),
             .webFetch(let id, _),
             .webResults(let id, _):
            return id
        case .toolCall(let id, _, _, _, _):
            return id
        case .notice(let notice):
            return notice.id.uuidString
        }
    }
}

/// Renders the wire history into displayable rows.
///
/// The transcript is derived rather than stored. `ChatSession.messages` is the
/// only source of truth, so what the user sees is by construction what the model
/// sees — no second display model to drift out of sync.
public enum TranscriptBuilder {
    public static func build(from session: ChatSession) -> [TranscriptItem] {
        // Tool results arrive in the *next* user turn, so index them up front and
        // attach each to the call it answers.
        var resultsByCallID: [String: ToolResultView] = [:]
        for message in session.messages where message.role == .user {
            for block in message.content where block["type"]?.stringValue == "tool_result" {
                guard let callID = block["tool_use_id"]?.stringValue else { continue }
                resultsByCallID[callID] = ToolResultView(
                    text: extractText(from: block["content"]),
                    isError: block["is_error"]?.boolValue ?? false
                )
            }
        }

        let noticesByIndex = Dictionary(grouping: session.notices, by: \.afterMessageIndex)

        var items: [TranscriptItem] = []
        for (messageIndex, message) in session.messages.enumerated() {
            for (blockIndex, block) in message.content.enumerated() {
                let id = "\(messageIndex)-\(blockIndex)"
                guard let item = makeItem(
                    block: block,
                    role: message.role,
                    id: id,
                    resultsByCallID: resultsByCallID
                ) else { continue }
                items.append(item)
            }

            for notice in noticesByIndex[messageIndex] ?? [] {
                items.append(.notice(notice))
            }
        }

        // Notices recorded before any message exists (an auth failure on the very
        // first send) still need somewhere to go.
        for notice in session.notices where notice.afterMessageIndex >= session.messages.count {
            items.append(.notice(notice))
        }

        return items
    }

    private static func makeItem(
        block: JSONValue,
        role: WireMessage.Role,
        id: String,
        resultsByCallID: [String: ToolResultView]
    ) -> TranscriptItem? {
        switch block["type"]?.stringValue {
        case "text":
            let text = block["text"]?.stringValue ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return role == .user ? .userText(id: id, text: text) : .assistantText(id: id, text: text)

        case "thinking":
            let text = block["thinking"]?.stringValue ?? ""
            // With `display: "omitted"` these arrive empty; nothing to show.
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .thinking(id: id, text: text)

        case "tool_use":
            guard let callID = block["id"]?.stringValue,
                  let name = block["name"]?.stringValue else { return nil }
            return .toolCall(
                id: id,
                callID: callID,
                name: name,
                input: block["input"] ?? .object([:]),
                result: resultsByCallID[callID]
            )

        case "server_tool_use":
            let name = block["name"]?.stringValue ?? ""
            let input = block["input"]
            if name == "web_search" {
                return .webSearch(id: id, query: input?["query"]?.stringValue ?? "")
            }
            if name == "web_fetch" {
                return .webFetch(id: id, url: input?["url"]?.stringValue ?? "")
            }
            return nil

        case "web_search_tool_result", "web_fetch_tool_result":
            let links = extractLinks(from: block["content"])
            guard !links.isEmpty else { return nil }
            return .webResults(id: id, links: links)

        // `tool_result` is rendered with its call, and `compaction` is
        // bookkeeping the user doesn't need to see.
        default:
            return nil
        }
    }

    /// Tool result content is either a bare string or an array of text blocks.
    private static func extractText(from content: JSONValue?) -> String {
        guard let content else { return "" }
        if let text = content.stringValue { return text }
        guard let blocks = content.arrayValue else { return "" }
        return blocks
            .compactMap { $0["text"]?.stringValue }
            .joined(separator: "\n")
    }

    private static func extractLinks(from content: JSONValue?) -> [WebResultLink] {
        guard let content else { return [] }

        // Web search returns a list of results; web fetch returns a single
        // document object.
        if let results = content.arrayValue {
            return results.compactMap { result in
                guard let url = result["url"]?.stringValue else { return nil }
                return WebResultLink(title: result["title"]?.stringValue ?? url, url: url)
            }
        }
        if let url = content["url"]?.stringValue {
            let title = content["document"]?["title"]?.stringValue ?? url
            return [WebResultLink(title: title, url: url)]
        }
        return []
    }
}
