import XCTest
@testable import CoworkKit

/// Builds a throwaway workspace on disk for tool tests.
final class TemporaryWorkspace {
    let root: URL
    let path: WorkspacePath

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cowork-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        path = WorkspacePath(root: root)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var context: ToolContext { context() }

    func context(javascriptTimeout: TimeInterval = 5) -> ToolContext {
        ToolContext(workspace: path, skills: .empty, javascriptTimeout: javascriptTimeout)
    }

    @discardableResult
    func write(_ contents: String, to relativePath: String) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url)
        return url
    }

    func read(_ relativePath: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }
}

final class EditFileToolTests: XCTestCase {
    private var workspace: TemporaryWorkspace!
    private let tool = EditFileTool()

    override func setUpWithError() throws {
        workspace = try TemporaryWorkspace()
    }

    func testSingleMatchIsReplacedAndDiffed() async throws {
        try workspace.write("alpha\nbeta\ngamma\n", to: "notes.md")

        let output = try await tool.execute(
            ["path": "notes.md", "old_string": "beta", "new_string": "BETA"],
            context: workspace.context
        )

        XCTAssertFalse(output.isError)
        XCTAssertEqual(try workspace.read("notes.md"), "alpha\nBETA\ngamma\n")
        XCTAssertTrue(output.text.contains("@@"), "expected a diff hunk, got: \(output.text)")
        XCTAssertTrue(output.text.contains("-beta"))
        XCTAssertTrue(output.text.contains("+BETA"))
    }

    func testMissingAnchorFailsWithoutTouchingTheFile() async throws {
        try workspace.write("alpha\n", to: "notes.md")

        let output = try await tool.execute(
            ["path": "notes.md", "old_string": "nope", "new_string": "x"],
            context: workspace.context
        )

        XCTAssertTrue(output.isError)
        XCTAssertEqual(try workspace.read("notes.md"), "alpha\n")
    }

    func testAmbiguousAnchorIsRefusedRatherThanGuessed() async throws {
        // Two matches with replace_all unset is the case where picking one
        // silently would corrupt the file in a way nobody notices for a while.
        try workspace.write("x\nsame\ny\nsame\n", to: "notes.md")

        let output = try await tool.execute(
            ["path": "notes.md", "old_string": "same", "new_string": "other"],
            context: workspace.context
        )

        XCTAssertTrue(output.isError)
        XCTAssertTrue(output.text.contains("2 matches"), output.text)
        XCTAssertEqual(try workspace.read("notes.md"), "x\nsame\ny\nsame\n")
    }

    func testReplaceAllChangesEveryOccurrence() async throws {
        try workspace.write("x\nsame\ny\nsame\n", to: "notes.md")

        let output = try await tool.execute(
            ["path": "notes.md", "old_string": "same", "new_string": "other", "replace_all": true],
            context: workspace.context
        )

        XCTAssertFalse(output.isError)
        XCTAssertEqual(try workspace.read("notes.md"), "x\nother\ny\nother\n")
    }

    func testNoOpEditIsRejected() async throws {
        try workspace.write("alpha\n", to: "notes.md")
        await XCTAssertThrowsErrorAsync(
            try await tool.execute(
                ["path": "notes.md", "old_string": "alpha", "new_string": "alpha"],
                context: workspace.context
            )
        )
    }

    func testEditOutsideWorkspaceIsRejected() async throws {
        await XCTAssertThrowsErrorAsync(
            try await tool.execute(
                ["path": "../escape.md", "old_string": "a", "new_string": "b"],
                context: workspace.context
            )
        )
    }
}

final class ReadFileToolTests: XCTestCase {
    private var workspace: TemporaryWorkspace!
    private let tool = ReadFileTool()

    override func setUpWithError() throws {
        workspace = try TemporaryWorkspace()
    }

    func testNumbersLinesAndHonoursOffsetAndLimit() async throws {
        try workspace.write((1...10).map { "line \($0)" }.joined(separator: "\n"), to: "big.txt")

        let output = try await tool.execute(
            ["path": "big.txt", "offset": 3, "limit": 2],
            context: workspace.context
        )

        XCTAssertTrue(output.text.contains("line 3"))
        XCTAssertTrue(output.text.contains("line 4"))
        XCTAssertFalse(output.text.contains("line 5"))
        XCTAssertTrue(output.text.contains("more lines"), "should say how to read the rest")
    }

    func testBinaryFileIsRejected() async throws {
        let url = workspace.root.appendingPathComponent("blob.bin")
        try Data([0x00, 0x01, 0x02, 0xFF]).write(to: url)

        await XCTAssertThrowsErrorAsync(
            try await tool.execute(["path": "blob.bin"], context: workspace.context)
        )
    }
}

final class GlobPatternTests: XCTestCase {
    private func matches(_ pattern: String, _ path: String) throws -> Bool {
        try GlobPattern(pattern).matches(path)
    }

    func testSingleStarStaysWithinOneSegment() throws {
        XCTAssertTrue(try matches("*.md", "readme.md"))
        XCTAssertFalse(try matches("*.md", "docs/readme.md"))
    }

    func testDoubleStarCrossesDirectories() throws {
        XCTAssertTrue(try matches("**/*.swift", "Sources/App/Main.swift"))
        // `**/` means "zero or more directories", so a root-level file matches too.
        XCTAssertTrue(try matches("**/*.swift", "Main.swift"))
        XCTAssertFalse(try matches("**/*.swift", "Main.txt"))
    }

    func testCharacterClassesAndQuestionMark() throws {
        XCTAssertTrue(try matches("file?.txt", "file1.txt"))
        XCTAssertFalse(try matches("file?.txt", "file10.txt"))
        XCTAssertTrue(try matches("[ab]*.md", "alpha.md"))
        XCTAssertFalse(try matches("[ab]*.md", "gamma.md"))
        XCTAssertTrue(try matches("[!x]*.md", "alpha.md"))
        XCTAssertFalse(try matches("[!x]*.md", "xylophone.md"))
    }

    func testRegexMetacharactersInNamesAreLiteral() throws {
        XCTAssertTrue(try matches("a.b.txt", "a.b.txt"))
        XCTAssertFalse(try matches("a.b.txt", "axbytxt"))
    }
}

final class UnifiedDiffTests: XCTestCase {
    func testShowsOnlyTheChangedRegionWithContext() {
        let before = (1...20).map { "line \($0)" }.joined(separator: "\n")
        let after = before.replacingOccurrences(of: "line 10", with: "LINE TEN")

        let diff = UnifiedDiff.make(before: before, after: after, path: "f.txt")

        XCTAssertTrue(diff.contains("-line 10"))
        XCTAssertTrue(diff.contains("+LINE TEN"))
        XCTAssertTrue(diff.contains(" line 9"), "should include leading context")
        XCTAssertTrue(diff.contains(" line 11"), "should include trailing context")
        // Untouched distant lines stay out of the diff.
        XCTAssertFalse(diff.contains("line 1\n"))
    }

    func testIdenticalInputProducesNoDiff() {
        XCTAssertTrue(UnifiedDiff.make(before: "same", after: "same", path: "f.txt").isEmpty)
    }

    func testPureInsertionAtEnd() {
        let diff = UnifiedDiff.make(before: "a\nb", after: "a\nb\nc", path: "f.txt")
        XCTAssertTrue(diff.contains("+c"), diff)
    }
}

// MARK: - Async assertion helper

func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: String = "expected an error",
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail(message, file: file, line: line)
    } catch {
        // Expected.
    }
}
