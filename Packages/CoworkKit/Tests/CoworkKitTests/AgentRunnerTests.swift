import XCTest
@testable import CoworkKit

/// Replays scripted turns instead of calling the API, and records the requests
/// the runner built — which is where the loop's correctness actually shows up.
final class ScriptedClient: MessagesStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: [StreamedMessage]
    private var recorded: [MessagesRequestSpec] = []

    init(turns: [StreamedMessage]) {
        self.remaining = turns
    }

    var receivedSpecs: [MessagesRequestSpec] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func stream(_ spec: MessagesRequestSpec) -> AsyncThrowingStream<StreamEvent, Error> {
        lock.lock()
        recorded.append(spec)
        let message = remaining.isEmpty
            ? StreamedMessage(content: [["type": "text", "text": "done"]], stopReason: "end_turn")
            : remaining.removeFirst()
        lock.unlock()

        return AsyncThrowingStream { continuation in
            continuation.yield(.completed(message))
            continuation.finish()
        }
    }
}

final class AgentRunnerTests: XCTestCase {
    private var workspace: TemporaryWorkspace!

    override func setUpWithError() throws {
        workspace = try TemporaryWorkspace()
    }

    // MARK: - Fixtures

    private func toolUseTurn(_ calls: [(id: String, name: String, input: JSONValue)]) -> StreamedMessage {
        StreamedMessage(
            content: calls.map { call in
                [
                    "type": "tool_use",
                    "id": .string(call.id),
                    "name": .string(call.name),
                    "input": call.input,
                ]
            },
            stopReason: "tool_use"
        )
    }

    private func endTurn(_ text: String = "All done") -> StreamedMessage {
        StreamedMessage(content: [["type": "text", "text": .string(text)]], stopReason: "end_turn")
    }

    private func drain(
        client: ScriptedClient,
        settings: AppSettings = AppSettings(),
        decision: PermissionDecision = .allowOnce
    ) async -> [AgentEvent] {
        let permissions = PermissionEngine(policies: settings.permissions) { _ in decision }
        let runner = AgentRunner(
            client: client,
            registry: ToolRegistry(),
            permissions: permissions
        )

        var events: [AgentEvent] = []
        for await event in runner.run(
            messages: [.user(text: "go")],
            context: workspace.context,
            settings: settings,
            workspaceName: "Test"
        ) {
            events.append(event)
        }
        return events
    }

    // MARK: - Tests

    func testAllToolResultsGoBackInOneUserMessageInOrder() async throws {
        try workspace.write("first", to: "a.txt")
        try workspace.write("second", to: "b.txt")

        let client = ScriptedClient(turns: [
            toolUseTurn([
                (id: "call_a", name: "read_file", input: ["path": "a.txt"]),
                (id: "call_b", name: "read_file", input: ["path": "b.txt"]),
            ]),
            endTurn(),
        ])

        _ = await drain(client: client)

        // Splitting results across messages trains the model out of parallel
        // tool calls; dropping one makes the next request a 400.
        let followUp = try XCTUnwrap(client.receivedSpecs.last)
        let lastMessage = try XCTUnwrap(followUp.messages.last)
        XCTAssertEqual(lastMessage.role, .user)

        let results = lastMessage.content.filter { $0["type"]?.stringValue == "tool_result" }
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.map { $0["tool_use_id"]?.stringValue }, ["call_a", "call_b"])
    }

    func testFailedToolStillReturnsAResultMarkedAsError() async throws {
        let client = ScriptedClient(turns: [
            toolUseTurn([(id: "call_x", name: "read_file", input: ["path": "missing.txt"])]),
            endTurn(),
        ])

        _ = await drain(client: client)

        let results = try XCTUnwrap(client.receivedSpecs.last?.messages.last?.content)
        let result = try XCTUnwrap(results.first { $0["tool_use_id"]?.stringValue == "call_x" })
        XCTAssertEqual(result["is_error"]?.boolValue, true)
        // The loop must not abandon the turn — the model can recover from this.
        XCTAssertEqual(client.receivedSpecs.count, 2)
    }

    func testUnknownToolNameIsReportedRatherThanCrashingTheRun() async throws {
        let client = ScriptedClient(turns: [
            toolUseTurn([(id: "call_y", name: "not_a_tool", input: .object([:]))]),
            endTurn(),
        ])

        _ = await drain(client: client)

        let results = try XCTUnwrap(client.receivedSpecs.last?.messages.last?.content)
        let result = try XCTUnwrap(results.first { $0["tool_use_id"]?.stringValue == "call_y" })
        XCTAssertEqual(result["is_error"]?.boolValue, true)
    }

    func testDeniedPermissionComesBackAsAResultAndTheRunContinues() async throws {
        var settings = AppSettings()
        settings.permissions = ["write_file": .ask]

        let client = ScriptedClient(turns: [
            toolUseTurn([(
                id: "call_w",
                name: "write_file",
                input: ["path": "new.txt", "content": "hello"]
            )]),
            endTurn(),
        ])

        let events = await drain(
            client: client,
            settings: settings,
            decision: .deny(reason: "not now")
        )

        let results = try XCTUnwrap(client.receivedSpecs.last?.messages.last?.content)
        let result = try XCTUnwrap(results.first { $0["tool_use_id"]?.stringValue == "call_w" })
        XCTAssertEqual(result["is_error"]?.boolValue, true)

        // The file must not exist — a denial has to actually deny.
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: WorkspacePath.fsPath(workspace.root.appendingPathComponent("new.txt"))
            )
        )

        let noticed = events.contains { event in
            if case .notice(let kind, _) = event { return kind == .permissionDenied }
            return false
        }
        XCTAssertTrue(noticed)
        XCTAssertTrue(finishReason(of: events)?.isSuccess == true)
    }

    func testAllowedPermissionLetsTheWriteThrough() async throws {
        var settings = AppSettings()
        settings.permissions = ["write_file": .ask]

        let client = ScriptedClient(turns: [
            toolUseTurn([(
                id: "call_w",
                name: "write_file",
                input: ["path": "new.txt", "content": "hello"]
            )]),
            endTurn(),
        ])

        _ = await drain(client: client, settings: settings, decision: .allowOnce)
        XCTAssertEqual(try workspace.read("new.txt"), "hello")
    }

    func testIterationLimitStopsTheLoop() async throws {
        try workspace.write("x", to: "a.txt")

        var settings = AppSettings()
        settings.maxAgentIterations = 3

        // A model that never stops asking for tools.
        let client = ScriptedClient(turns: (0..<10).map { index in
            toolUseTurn([(id: "call_\(index)", name: "read_file", input: ["path": "a.txt"])])
        })

        let events = await drain(client: client, settings: settings)

        XCTAssertEqual(client.receivedSpecs.count, 3)
        guard case .iterationLimit(let limit)? = finishReason(of: events) else {
            return XCTFail("expected the run to stop at the iteration limit")
        }
        XCTAssertEqual(limit, 3)
    }

    func testPauseTurnResumesWithoutAddingAUserMessage() async throws {
        let client = ScriptedClient(turns: [
            StreamedMessage(
                content: [["type": "text", "text": "searching"]],
                stopReason: "pause_turn"
            ),
            endTurn(),
        ])

        _ = await drain(client: client)

        XCTAssertEqual(client.receivedSpecs.count, 2)
        // Resuming a paused turn means re-sending with the assistant turn
        // appended and nothing else — an extra user message would derail it.
        let resumed = try XCTUnwrap(client.receivedSpecs.last)
        XCTAssertEqual(resumed.messages.last?.role, .assistant)
    }

    func testRefusalStopsTheRunAndIsSurfaced() async throws {
        let client = ScriptedClient(turns: [
            StreamedMessage(content: [], stopReason: "refusal"),
        ])

        let events = await drain(client: client)

        guard case .refused? = finishReason(of: events) else {
            return XCTFail("expected a refusal finish")
        }
        XCTAssertTrue(events.contains { event in
            if case .notice(let kind, _) = event { return kind == .refusal }
            return false
        })
    }

    func testSystemPromptCarriesTheCacheBreakpointAndKeepsTheDateOutOfIt() async throws {
        let client = ScriptedClient(turns: [endTurn()])
        _ = await drain(client: client)

        let system = try XCTUnwrap(client.receivedSpecs.first?.system)
        XCTAssertEqual(system.count, 2)
        // Block 0 is the stable prompt and holds the breakpoint; block 1 is the
        // date and must sit *after* it, or every midnight would drop the cache.
        XCTAssertNotNil(system[0]["cache_control"])
        XCTAssertNil(system[1]["cache_control"])
        XCTAssertTrue(system[1]["text"]?.stringValue?.contains("Today's date") == true)
    }

    private func finishReason(of events: [AgentEvent]) -> AgentFinishReason? {
        for event in events.reversed() {
            if case .runFinished(let reason) = event { return reason }
        }
        return nil
    }
}

final class PromptCacheTests: XCTestCase {
    func testBreakpointsGoOnUserMessagesOnly() {
        // `cache_control` is invalid on a thinking block, and assistant turns
        // frequently end with one — so markers stay on user turns, which only
        // ever contain text and tool_result blocks.
        let messages: [WireMessage] = [
            .user(text: "one"),
            .assistant(content: [["type": "thinking", "thinking": "hmm", "signature": "s"]]),
            .user(text: "two"),
            .assistant(content: [["type": "text", "text": "reply"]]),
        ]

        let marked = PromptCache.applyingBreakpoints(to: messages)

        XCTAssertNotNil(marked[2].content.last?["cache_control"])
        XCTAssertNotNil(marked[0].content.last?["cache_control"])
        XCTAssertNil(marked[1].content.last?["cache_control"])
        XCTAssertNil(marked[3].content.last?["cache_control"])
    }

    func testNoMoreThanTheBreakpointBudgetIsUsed() {
        let messages: [WireMessage] = (0..<10).map { .user(text: "m\($0)") }
        let marked = PromptCache.applyingBreakpoints(to: messages)

        let count = marked.reduce(0) { total, message in
            total + message.content.filter { $0["cache_control"] != nil }.count
        }
        XCTAssertEqual(count, PromptCache.messageBreakpointLimit)
    }
}
