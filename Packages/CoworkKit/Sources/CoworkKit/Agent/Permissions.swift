import Foundation

/// What should happen when the model asks to run a given tool.
public enum PermissionPolicy: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Run without interrupting the user.
    case allow
    /// Pause the agent and show an approval card in the transcript.
    case ask
    /// Never run; tell the model it was blocked.
    case deny

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .allow: return "Allow"
        case .ask: return "Ask"
        case .deny: return "Block"
        }
    }
}

/// A pending approval, surfaced to the UI.
public struct PermissionRequest: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let toolName: String
    /// One line the user can act on: "Write to notes.md".
    public let summary: String
    /// The full tool input, pretty-printed, for the expandable detail view.
    public let details: String

    public init(id: UUID = UUID(), toolName: String, summary: String, details: String) {
        self.id = id
        self.toolName = toolName
        self.summary = summary
        self.details = details
    }
}

public enum PermissionDecision: Sendable, Equatable {
    case allowOnce
    /// Stops asking for this tool for the rest of the session.
    case allowForSession
    case deny(reason: String?)
}

public enum PermissionOutcome: Sendable, Equatable {
    case allowed
    case denied(reason: String)
}

/// Decides whether a tool call runs, asking the user when policy says to.
///
/// An `ask` suspends the agent loop on a continuation until the UI resolves the
/// request. A denial is *not* an error: it comes back to the model as a normal
/// `tool_result` explaining what happened, so it can pick a different approach
/// instead of stalling.
public actor PermissionEngine {
    public typealias Prompt = @Sendable (PermissionRequest) async -> PermissionDecision

    private var policies: [String: PermissionPolicy]
    private var allowedForSession: Set<String> = []
    private let prompt: Prompt

    public init(policies: [String: PermissionPolicy] = [:], prompt: @escaping Prompt) {
        self.policies = policies
        self.prompt = prompt
    }

    public func updatePolicies(_ policies: [String: PermissionPolicy]) {
        self.policies = policies
    }

    public func evaluate(tool: any Tool, input: JSONValue) async -> PermissionOutcome {
        let policy = policies[tool.name] ?? tool.defaultPolicy

        switch policy {
        case .allow:
            return .allowed

        case .deny:
            return .denied(
                reason: "The user has blocked the '\(tool.name)' tool in Settings. "
                    + "Do not try it again this session; find another way or ask the user."
            )

        case .ask:
            if allowedForSession.contains(tool.name) { return .allowed }

            let request = PermissionRequest(
                toolName: tool.name,
                summary: tool.approvalSummary(for: input),
                details: input.prettyString()
            )

            switch await prompt(request) {
            case .allowOnce:
                return .allowed
            case .allowForSession:
                allowedForSession.insert(tool.name)
                return .allowed
            case .deny(let reason):
                let detail = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let detail, !detail.isEmpty {
                    return .denied(reason: "The user declined this action. They said: \(detail)")
                }
                return .denied(
                    reason: "The user declined this action. Do not retry it — "
                        + "explain what you wanted to do and ask how they'd like to proceed."
                )
            }
        }
    }
}
