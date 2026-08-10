import XCTest
@testable import CoworkKit

final class JavaScriptSandboxTests: XCTestCase {
    private var workspace: TemporaryWorkspace!
    private let tool = JavaScriptTool()

    override func setUpWithError() throws {
        workspace = try TemporaryWorkspace()
    }

    private func run(_ code: String, timeout: TimeInterval = 5) async throws -> ToolOutput {
        try await tool.execute(
            ["code": .string(code)],
            context: workspace.context(javascriptTimeout: timeout)
        )
    }

    func testReturnsTheFinalExpression() async throws {
        let output = try await run("[1, 2, 3, 4].reduce((a, b) => a + b, 0)")
        XCTAssertFalse(output.isError)
        XCTAssertTrue(output.text.contains("10"), output.text)
    }

    func testLogTakesMultipleArguments() async throws {
        let output = try await run(#"console.log("count", 3, true); undefined"#)
        XCTAssertFalse(output.isError)
        XCTAssertTrue(output.text.contains("count 3 true"), output.text)
    }

    func testObjectsPrintAsJSONRatherThanObjectObject() async throws {
        let output = try await run(#"log({ name: "a", values: [1, 2] }); undefined"#)
        XCTAssertTrue(output.text.contains("\"name\""), output.text)
        XCTAssertFalse(output.text.contains("[object Object]"), output.text)
    }

    func testReadsAndWritesInsideTheWorkspace() async throws {
        try workspace.write("hello world", to: "input.txt")

        let output = try await run("""
            const text = readFile("input.txt");
            writeFile("out/upper.txt", text.toUpperCase());
            text.length
            """)

        XCTAssertFalse(output.isError, output.text)
        XCTAssertEqual(try workspace.read("out/upper.txt"), "HELLO WORLD")
        XCTAssertTrue(output.text.contains("out/upper.txt"), "should report what it wrote")
    }

    func testHostFunctionsAreSandboxedToTheWorkspace() async throws {
        // The JS bridge routes through the same `WorkspacePath.resolve` gate as
        // every other tool, so it is not a side door around the sandbox.
        let output = try await run(#"readFile("../../../etc/passwd")"#)
        XCTAssertTrue(output.isError, output.text)
    }

    func testWriteOutsideTheWorkspaceFails() async throws {
        let output = try await run(#"writeFile("../escaped.txt", "nope"); "wrote""#)
        XCTAssertTrue(output.isError, output.text)
    }

    func testSyntaxErrorIsReportedAsAToolError() async throws {
        let output = try await run("this is not javascript {{{")
        XCTAssertTrue(output.isError)
        XCTAssertTrue(output.text.contains("JavaScript error"), output.text)
    }

    func testThrownErrorKeepsTheOutputProducedBeforeIt() async throws {
        let output = try await run(#"log("before"); throw new Error("boom");"#)
        XCTAssertTrue(output.isError)
        XCTAssertTrue(output.text.contains("boom"), output.text)
        XCTAssertTrue(output.text.contains("before"), output.text)
    }

    func testEmptyOutputExplainsItself() async throws {
        let output = try await run("var x = 1;")
        XCTAssertFalse(output.isError)
        XCTAssertTrue(output.text.contains("log"), output.text)
    }

    /// The documented limitation: iOS exposes no way to interrupt a running
    /// script, so a long run is reported and abandoned rather than hanging the
    /// agent. The script here self-terminates after a few seconds so the test
    /// process doesn't leave a thread spinning.
    func testOverrunningScriptIsReportedAsATimeout() async throws {
        let output = try await run(
            "const start = Date.now(); while (Date.now() - start < 4000) {} 'never'",
            timeout: 1
        )
        XCTAssertTrue(output.isError)
        XCTAssertTrue(output.text.contains("still running"), output.text)
    }

    func testEachRunStartsWithACleanGlobalScope() async throws {
        _ = try await run("globalThis.leaked = 'from the first run'; undefined")
        let output = try await run("typeof globalThis.leaked")
        XCTAssertTrue(output.text.contains("undefined"), output.text)
    }
}
