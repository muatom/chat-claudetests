import Foundation

/// An out-of-band event worth showing in the transcript that has no place in
/// the wire history — an error, a refusal, a cancellation, a compaction.
public struct SessionNotice: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case error
        case refusal
        case cancelled
        case info
        case compacted
        case permissionDenied
    }

    public var id: UUID
    public var kind: Kind
    public var text: String
    /// Renders immediately after this index in `messages`.
    public var afterMessageIndex: Int
    public var date: Date

    public init(
        id: UUID = UUID(),
        kind: Kind,
        text: String,
        afterMessageIndex: Int,
        date: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.afterMessageIndex = afterMessageIndex
        self.date = date
    }
}

/// One conversation.
///
/// `messages` is the single source of truth: it is exactly what gets sent to the
/// API, and the transcript is rendered from it rather than from a parallel
/// display model. That keeps what the user sees and what the model sees from
/// drifting apart — a class of bug that is miserable to debug once it starts.
public struct ChatSession: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var modelID: String
    public var messages: [WireMessage]
    public var notices: [SessionNotice]
    public var usage: Usage
    public var workspaceRootID: UUID?

    public init(
        id: UUID = UUID(),
        title: String = "New session",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        modelID: String = AnthropicModel.opus5.id,
        messages: [WireMessage] = [],
        notices: [SessionNotice] = [],
        usage: Usage = Usage(),
        workspaceRootID: UUID? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.modelID = modelID
        self.messages = messages
        self.notices = notices
        self.usage = usage
        self.workspaceRootID = workspaceRootID
    }

    public var model: AnthropicModel { AnthropicModel.model(withID: modelID) }

    public var isEmpty: Bool { messages.isEmpty }

    /// First line of the first user message, for the session list.
    public func derivedTitle() -> String {
        guard let first = messages.first(where: { $0.role == .user }) else { return "New session" }
        let text = first.content
            .filter { $0["type"]?.stringValue == "text" }
            .compactMap { $0["text"]?.stringValue }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !text.isEmpty else { return "New session" }
        let line = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        return line.count > 60 ? String(line.prefix(60)) + "…" : line
    }

    /// Last visible assistant text, for the session list subtitle.
    public func preview() -> String {
        for message in messages.reversed() where message.role == .assistant {
            let text = message.content
                .filter { $0["type"]?.stringValue == "text" }
                .compactMap { $0["text"]?.stringValue }
                .joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                return text.count > 120 ? String(text.prefix(120)) + "…" : text
            }
        }
        return ""
    }

    public var summary: SessionSummary {
        SessionSummary(
            id: id,
            title: title,
            updatedAt: updatedAt,
            messageCount: messages.count,
            preview: preview(),
            modelID: modelID
        )
    }
}

/// The lightweight header stored alongside each session so the list screen
/// doesn't have to decode every full conversation.
public struct SessionSummary: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var title: String
    public var updatedAt: Date
    public var messageCount: Int
    public var preview: String
    public var modelID: String

    public init(
        id: UUID,
        title: String,
        updatedAt: Date,
        messageCount: Int,
        preview: String,
        modelID: String
    ) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.messageCount = messageCount
        self.preview = preview
        self.modelID = modelID
    }
}
