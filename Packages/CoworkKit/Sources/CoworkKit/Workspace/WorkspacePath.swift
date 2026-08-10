import Foundation

public enum WorkspaceError: Error, Sendable, Equatable {
    case escapesWorkspace(requested: String)
    case notFound(String)
    case notAFile(String)
    case notADirectory(String)
    case fileTooLarge(path: String, bytes: Int, limit: Int)
    case notTextFile(String)
    case noWorkspaceSelected
    case accessDenied(String)
}

extension WorkspaceError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .escapesWorkspace(let requested):
            return "'\(requested)' is outside the workspace. Paths must stay inside the folder you granted access to."
        case .notFound(let path):
            return "No such file or directory: \(path)"
        case .notAFile(let path):
            return "\(path) is a directory, not a file."
        case .notADirectory(let path):
            return "\(path) is a file, not a directory."
        case .fileTooLarge(let path, let bytes, let limit):
            return "\(path) is \(bytes) bytes, over the \(limit) byte limit for a single read."
        case .notTextFile(let path):
            return "\(path) is not valid UTF-8 text."
        case .noWorkspaceSelected:
            return "No workspace is selected. Pick one in Settings."
        case .accessDenied(let path):
            return "The system denied access to \(path). Re-import the folder in Settings."
        }
    }
}

/// The single gate between model-supplied paths and the filesystem.
///
/// Every path the model produces is untrusted input. No tool may call
/// `FileManager` on a raw string — they all go through `resolve(_:)`, which
/// guarantees the returned URL is inside the workspace root.
///
/// Two escapes are blocked, and they need different treatment:
///
///  * **Lexical** — `../../../etc/passwd`. Caught by standardising the path and
///    comparing prefixes.
///  * **Symbolic** — a symlink inside the workspace pointing out of it. Not
///    visible lexically, so the deepest *existing* ancestor is resolved through
///    symlinks and re-checked. Checking only the leaf would miss a symlinked
///    parent directory, and checking only existing paths would let a write to a
///    not-yet-created file slip through.
public struct WorkspacePath: Sendable {
    /// Canonical root: standardised and symlink-resolved once, up front.
    public let root: URL

    /// Refuse to read more than this into memory in one go. Anything larger is
    /// a job for `grep` or `run_javascript`, not for the context window.
    public static let maxReadBytes = 2 * 1024 * 1024

    public init(root: URL) {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Resolves a model-supplied path to a URL guaranteed to sit inside the root.
    public func resolve(_ raw: String) throws -> URL {
        let candidate = lexicallyResolve(raw)
        guard contains(candidate) else {
            throw WorkspaceError.escapesWorkspace(requested: raw)
        }
        try assertNoSymlinkEscape(candidate, requested: raw)
        return candidate
    }

    /// Workspace-relative path for display and for tool output.
    public func displayPath(for url: URL) -> String {
        let full = Self.fsPath(url.standardizedFileURL)
        let rootPath = Self.fsPath(root)
        guard full.hasPrefix(rootPath) else { return full }
        let relative = String(full.dropFirst(rootPath.count))
        let trimmed = relative.hasPrefix("/") ? String(relative.dropFirst()) : relative
        return trimmed.isEmpty ? "." : trimmed
    }

    // MARK: - Internals

    /// Interprets the many ways a model writes a path, then normalises `.` / `..`.
    ///
    /// Accepted, and all meaning the same file:
    ///   `notes.md`, `./notes.md`, `/notes.md`, `~/notes.md`,
    ///   and the genuine absolute path when it already points inside the root.
    ///
    /// A leading `/` is treated as *workspace*-absolute rather than
    /// filesystem-absolute, because that is what a model almost always means and
    /// the alternative is an escape attempt anyway.
    private func lexicallyResolve(_ raw: String) -> URL {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if path.isEmpty || path == "." || path == "./" || path == "/" {
            return root
        }

        // A real absolute path that already lives inside the root is honoured
        // as-is; anything else absolute is reinterpreted as root-relative.
        let rootPath = Self.fsPath(root)
        if path.hasPrefix(rootPath) {
            return URL(fileURLWithPath: path).standardizedFileURL
        }

        if path.hasPrefix("~") {
            path = String(path.dropFirst())
        }
        while path.hasPrefix("/") {
            path = String(path.dropFirst())
        }
        if path.hasPrefix("./") {
            path = String(path.dropFirst(2))
        }

        // `.absoluteURL` folds in the base before `standardizedFileURL`
        // collapses `.` and `..` lexically — that collapse is what makes the
        // prefix check below meaningful.
        return URL(fileURLWithPath: path, relativeTo: root).absoluteURL.standardizedFileURL
    }

    private func contains(_ url: URL) -> Bool {
        let rootPath = Self.fsPath(root)
        let candidate = Self.fsPath(url.standardizedFileURL)
        if candidate == rootPath { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidate.hasPrefix(prefix)
    }

    /// Walks up to the deepest component that actually exists, resolves symlinks
    /// there, and re-checks containment.
    ///
    /// This catches `workspace/link -> /etc` for both `link` itself and for
    /// `link/passwd`, including when the leaf does not exist yet (a write).
    private func assertNoSymlinkEscape(_ url: URL, requested: String) throws {
        let fileManager = FileManager.default
        var probe = url.standardizedFileURL

        while !fileManager.fileExists(atPath: Self.fsPath(probe)) {
            let parent = probe.deletingLastPathComponent().standardizedFileURL
            // Guard against a non-terminating walk at the filesystem root.
            if Self.fsPath(parent) == Self.fsPath(probe) { return }
            probe = parent
        }

        let resolved = probe.resolvingSymlinksInPath().standardizedFileURL
        guard contains(resolved) else {
            throw WorkspaceError.escapesWorkspace(requested: requested)
        }
    }

    static func fsPath(_ url: URL) -> String {
        url.path(percentEncoded: false)
    }
}
