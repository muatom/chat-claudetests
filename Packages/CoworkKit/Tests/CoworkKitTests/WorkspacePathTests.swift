import XCTest
@testable import CoworkKit

/// The security boundary of the whole app. Every path the model produces goes
/// through `resolve(_:)`, so these are the tests that matter most.
final class WorkspacePathTests: XCTestCase {
    private var root: URL!
    private var workspace: WorkspacePath!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cowork-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        workspace = WorkspacePath(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Accepted forms

    func testEquivalentPathSpellingsResolveToTheSameFile() throws {
        let expected = try workspace.resolve("notes.md")
        for spelling in ["./notes.md", "/notes.md", "~/notes.md", "dir/../notes.md"] {
            XCTAssertEqual(
                try workspace.resolve(spelling),
                expected,
                "'\(spelling)' should resolve to the same file"
            )
        }
    }

    func testEmptyAndDotResolveToRoot() throws {
        for spelling in ["", ".", "/", "  "] {
            XCTAssertEqual(try workspace.resolve(spelling).standardizedFileURL, root.standardizedFileURL)
        }
    }

    func testGenuineAbsolutePathInsideRootIsAccepted() throws {
        let inside = root.appendingPathComponent("sub/file.txt")
        let resolved = try workspace.resolve(WorkspacePath.fsPath(inside))
        XCTAssertEqual(resolved.standardizedFileURL, inside.standardizedFileURL)
    }

    func testNestedPathThatDoesNotExistYetIsAllowed() throws {
        // Writes must be able to target a file whose parents don't exist.
        XCTAssertNoThrow(try workspace.resolve("a/b/c/new.txt"))
    }

    // MARK: - Lexical escapes

    func testParentTraversalIsRejected() {
        for attempt in ["../outside.txt", "a/../../outside.txt", "../../../../etc/passwd"] {
            XCTAssertThrowsError(try workspace.resolve(attempt), "'\(attempt)' should be rejected") { error in
                XCTAssertEqual(error as? WorkspaceError, .escapesWorkspace(requested: attempt))
            }
        }
    }

    func testAbsolutePathOutsideRootIsReinterpretedNotEscaped() throws {
        // `/etc/passwd` is treated as workspace-relative `etc/passwd`, which is
        // inside the sandbox — never the real `/etc/passwd`.
        let resolved = try workspace.resolve("/etc/passwd")
        XCTAssertTrue(
            WorkspacePath.fsPath(resolved).hasPrefix(WorkspacePath.fsPath(root)),
            "resolved to \(resolved) which is outside \(root!)"
        )
        XCTAssertEqual(workspace.displayPath(for: resolved), "etc/passwd")
    }

    // MARK: - Symlink escapes

    func testSymlinkPointingOutOfWorkspaceIsRejected() throws {
        let outside = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cowork-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }

        let secret = outside.appendingPathComponent("secret.txt")
        try Data("classified".utf8).write(to: secret)

        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape"),
            withDestinationURL: outside
        )

        // The link itself, and anything reached through it — including a file
        // that does not exist yet, which is the write case.
        XCTAssertThrowsError(try workspace.resolve("escape"))
        XCTAssertThrowsError(try workspace.resolve("escape/secret.txt"))
        XCTAssertThrowsError(try workspace.resolve("escape/newfile.txt"))
    }

    func testSymlinkStayingInsideWorkspaceIsAllowed() throws {
        let target = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("alias"),
            withDestinationURL: target
        )

        XCTAssertNoThrow(try workspace.resolve("alias"))
        XCTAssertNoThrow(try workspace.resolve("alias/inside.txt"))
    }

    // MARK: - Display

    func testDisplayPathIsWorkspaceRelative() throws {
        let url = try workspace.resolve("sub/dir/file.txt")
        XCTAssertEqual(workspace.displayPath(for: url), "sub/dir/file.txt")
        XCTAssertEqual(workspace.displayPath(for: root), ".")
    }
}
