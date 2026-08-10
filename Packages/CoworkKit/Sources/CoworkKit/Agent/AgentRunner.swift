import Foundation

/// What the UI observes while the agent works.
public enum AgentEvent: Sendable {
    case runStarted
    case textDelta(String)
    case thinkingDelta(String)
    case toolStarted(id: String, name: String, input: JSONValue)
    case toolFinished(id: String, name: String, output: ToolOutput)
    /// A turn to append to `ChatSession.messages`. Emitted for both the
    /// assistant turn and the tool-result turn, so persistence stays incremental
    /// and a crash mid-run loses at most one turn.
    case messageAppended(WireMessage)
    case usageAdded(Usage)
    case notice(kind: SessionNotice.Kind, text: String)
    case runFinished(AgentFinishReason)
}

public enum AgentFinishReason: Sendable, Equatable {
    case completed
    case cancelled
    case iterationLimit(Int)
    case refused(String)
    case failed(String)

    public var isSuccess: Bool {
        if case .completed = self { return true }
        return false
    }
}

/// Drives the tool-use loop.
///
/// There is no SDK tool runner for Swift, so this is the loop by hand. The parts
/// that are easy to get subtly wrong, and are therefore deliberate here:
///
///  * The assistant turn is appended **verbatim** before tools run. Thinking
///    blocks and their signatures have to survive back to the API unchanged.
///  * Every `tool_use` gets exactly one `tool_result`, and they all go back in a
///    **single** user message. Splitting them across messages teaches the model
///    to stop making parallel calls; dropping one makes the next request 400.
///  * A tool that fails still returns a result, with `is_error: true`. Errors are
///    information the model can act on, not a reason to abandon the turn.
public final class AgentRunner: Sendable {
    private let client: any MessagesStreaming
    private let registry: ToolRegistry
    private let permissions: PermissionEngine

    /// A server tool can pause a turn when it hits its own iteration limit; we
    /// resume by re-sending. Bounded so a pathological loop can't run forever.
    private static let maxPauseResumes = 5

    public init(client: any MessagesStreaming, registry: ToolRegistry, permissions: PermissionEngine) {
        self.client = client
        self.registry = registry
        self.permissions = permissions
    }

    public func run(
        messages: [WireMessage],
        context: ToolContext,
        settings: AppSettings,
        workspaceName: String
    ) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let task = Task {
                await self.execute(
                    messages: messages,
                    context: context,
                    settings: settings.normalized(),
                    workspaceName: workspaceName,
                    continuation: continuation
                )
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    // MARK: - The loop

    private func execute(
        messages: [WireMessage],
        context: ToolContext,
        settings: AppSettings,
        workspaceName: String,
        continuation: AsyncStream<AgentEvent>.Continuation
    ) async {
        continuation.yield(.runStarted)

        let system = SystemPromptBuilder.build(
            workspaceName: workspaceName,
            skills: context.skills,
            customInstructions: settings.customInstructions,
            webToolsEnabled: settings.enableWebTools
        )
        let toolDefinitions = registry.definitions(includeWebTools: settings.enableWebTools)

        var conversation = messages
        var iterations = 0
        var pauseResumes = 0

        while true {
            if Task.isCancelled {
                continuation.yield(.runFinished(.cancelled))
                return
            }

            iterations += 1
            if iterations > settings.maxAgentIterations {
                continuation.yield(.notice(
                    kind: .info,
                    text: "Stopped after \(settings.maxAgentIterations) steps. Send another message to continue."
                ))
                continuation.yield(.runFinished(.iterationLimit(settings.maxAgentIterations)))
                return
            }

            let spec = MessagesRequestSpec(
                model: settings.model,
                maxTokens: settings.maxTokens,
                system: system,
                messages: PromptCache.applyingBreakpoints(to: conversation),
                tools: toolDefinitions,
                effort: settings.effort,
                thinking: settings.thinking,
                enableCompaction: settings.enableCompaction,
                enableFallbacks: settings.enableFallbacks
            )

            var completed: StreamedMessage?
            do {
                for try await event in client.stream(spec) {
                    try Task.checkCancellation()
                    switch event {
                    case .textDelta(_, let text):
                        continuation.yield(.textDelta(text))
                    case .thinkingDelta(_, let text):
                        continuation.yield(.thinkingDelta(text))
                    case .completed(let message):
                        completed = message
                    case .messageStart, .blockStart, .inputJSONDelta, .blockStop, .messageDelta, .ping:
                        break
                    }
                }
            } catch is CancellationError {
                continuation.yield(.runFinished(.cancelled))
                return
            } catch {
                let text = Self.describe(error)
                continuation.yield(.notice(kind: .error, text: text))
                continuation.yield(.runFinished(.failed(text)))
                return
            }

            guard let message = completed else {
                let text = "The model returned an empty response."
                continuation.yield(.notice(kind: .error, text: text))
                continuation.yield(.runFinished(.failed(text)))
                return
            }

            continuation.yield(.usageAdded(message.usage))

            // Verbatim, before anything else: thinking signatures and server
            // tool blocks have to go back exactly as they arrived.
            let assistantTurn = WireMessage.assistant(content: message.content)
            conversation.append(assistantTurn)
            continuation.yield(.messageAppended(assistantTurn))

            switch StopReason(rawValue: message.stopReason ?? "end_turn") {
            case .toolUse:
                let toolUses = message.toolUses
                guard !toolUses.isEmpty else {
                    // stop_reason said tool_use but no client tool was called —
                    // nothing to answer, so treat the turn as finished rather
                    // than sending an empty user message the API would reject.
                    continuation.yield(.runFinished(.completed))
                    return
                }
                let results = await runTools(toolUses, context: context, continuation: continuation)
                let resultTurn = WireMessage(role: .user, content: results)
                conversation.append(resultTurn)
                continuation.yield(.messageAppended(resultTurn))

            case .pauseTurn:
                pauseResumes += 1
                guard pauseResumes <= Self.maxPauseResumes else {
                    continuation.yield(.notice(
                        kind: .info,
                        text: "A web tool kept pausing and was stopped after \(Self.maxPauseResumes) resumes."
                    ))
                    continuation.yield(.runFinished(.completed))
                    return
                }
                // The paused assistant turn is already appended; re-sending
                // resumes it server-side. No extra user message.

            case .refusal:
                let text = "Claude declined this request. Rephrasing it, or asking for a narrower "
                    + "piece of it, often works."
                continuation.yield(.notice(kind: .refusal, text: text))
                continuation.yield(.runFinished(.refused(text)))
                return

            case .maxTokens:
                continuation.yield(.notice(
                    kind: .info,
                    text: "The reply hit the output limit and was cut off. Ask it to continue, "
                        + "or raise Max response tokens in Settings."
                ))
                continuation.yield(.runFinished(.completed))
                return

            case .contextWindowExceeded:
                let text = "This conversation no longer fits in the context window. Start a new "
                    + "session, or turn on automatic compaction in Settings."
                continuation.yield(.notice(kind: .error, text: text))
                continuation.yield(.runFinished(.failed(text)))
                return

            case .endTurn, .stopSequence, .unknown:
                continuation.yield(.runFinished(.completed))
                return
            }
        }
    }

    // MARK: - Tool execution

    private func runTools(
        _ uses: [ToolUseRequest],
        context: ToolContext,
        continuation: AsyncStream<AgentEvent>.Continuation
    ) async -> [JSONValue] {
        var blocks: [String: JSONValue] = [:]

        let readOnly = uses.filter { registry.tool(named: $0.name)?.isReadOnly == true }
        let mutating = uses.filter { registry.tool(named: $0.name)?.isReadOnly != true }

        // Reads are independent, so run them together — on a phone the latency
        // saving on a fan-out of four file reads is very visible.
        if !readOnly.isEmpty {
            await withTaskGroup(of: (String, JSONValue).self) { group in
                for use in readOnly {
                    group.addTask {
                        await self.runOne(use, context: context, continuation: continuation)
                    }
                }
                for await (id, block) in group {
                    blocks[id] = block
                }
            }
        }

        // Writes run one at a time: two edits to the same file must not
        // interleave, and an approval prompt must not race another approval.
        for use in mutating {
            let (id, block) = await runOne(use, context: context, continuation: continuation)
            blocks[id] = block
        }

        // Restore the model's original ordering.
        return uses.compactMap { blocks[$0.id] }
    }

    private func runOne(
        _ use: ToolUseRequest,
        context: ToolContext,
        continuation: AsyncStream<AgentEvent>.Continuation
    ) async -> (String, JSONValue) {
        continuation.yield(.toolStarted(id: use.id, name: use.name, input: use.input))

        func finish(_ output: ToolOutput) -> (String, JSONValue) {
            continuation.yield(.toolFinished(id: use.id, name: use.name, output: output))
            return (use.id, Self.toolResultBlock(id: use.id, output: output))
        }

        guard let tool = registry.tool(named: use.name) else {
            return finish(.failure(
                "There is no tool named '\(use.name)' on this device. "
                    + "Use one of the tools listed in your tool definitions."
            ))
        }

        if case .denied(let reason) = await permissions.evaluate(tool: tool, input: use.input) {
            continuation.yield(.notice(
                kind: .permissionDenied,
                text: "Blocked: \(tool.approvalSummary(for: use.input))"
            ))
            return finish(.failure(reason))
        }

        if Task.isCancelled {
            return finish(.failure("The user stopped this run before the tool ran."))
        }

        do {
            return finish(try await tool.execute(use.input, context: context))
        } catch {
            // The model can usually recover from a tool failure — a bad path, a
            // missing file — so it comes back as a result rather than aborting.
            return finish(.failure(Self.describe(error)))
        }
    }

    static func toolResultBlock(id: String, output: ToolOutput) -> JSONValue {
        var block: JSONValue = [
            "type": "tool_result",
            "tool_use_id": .string(id),
            "content": [["type": "text", "text": .string(output.text)]],
        ]
        if output.isError {
            block.setValue(true, forKey: "is_error")
        }
        return block
    }

    /// Turns any error into the sentence the user should read. Public because
    /// the app surfaces failures raised outside the loop the same way.
    public static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
