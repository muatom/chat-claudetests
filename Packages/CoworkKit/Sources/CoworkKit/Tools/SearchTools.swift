import Foundation

/// Translates shell-style glob patterns into regular expressions.
///
/// Supported: `*` (any run of characters except `/`), `**` (any run including
/// `/`), `**/` (zero or more directory levels), `?` (one non-slash character),
/// and `[abc]` / `[!abc]` character classes. Everything else is literal.
///
/// Note that `*.md` matches only the top level; recursion needs `**/*.md`. That
/// is how ripgrep and friends behave, and the tool description says so, because
/// silently making `*` recursive surprises people in the other direction.
struct GlobPattern {
    private let regex: NSRegularExpression

    init(_ pattern: String) throws {
        regex = try NSRegularExpression(pattern: Self.regexSource(for: pattern), options: [])
    }

    func matches(_ path: String) -> Bool {
        let range = NSRange(path.startIndex..<path.endIndex, in: path)
        return regex.firstMatch(in: path, options: [], range: range) != nil
    }

    static func regexSource(for glob: String) -> String {
        let characters = Array(glob)
        var source = "^"
        var index = 0

        while index < characters.count {
            switch characters[index] {
            case "*":
                let isDoubleStar = index + 1 < characters.count && characters[index + 1] == "*"
                if isDoubleStar {
                    // `**/` collapses to "zero or more directories", so
                    // `**/*.md` also matches `readme.md` at the root.
                    if index + 2 < characters.count && characters[index + 2] == "/" {
                        source += "(?:.*/)?"
                        index += 3
                        continue
                    }
                    source += ".*"
                    index += 2
                    continue
                }
                source += "[^/]*"

            case "?":
                source += "[^/]"

            case "[":
                var cursor = index + 1
                var characterClass = "["
                if cursor < characters.count, characters[cursor] == "!" || characters[cursor] == "^" {
                    characterClass += "^"
                    cursor += 1
                }
                while cursor < characters.count, characters[cursor] != "]" {
                    if characters[cursor] == "\\" {
                        characterClass += "\\\\"
                    } else {
                        characterClass.append(characters[cursor])
                    }
                    cursor += 1
                }
                if cursor < characters.count {
                    source += characterClass + "]"
                    index = cursor + 1
                    continue
                }
                // Unterminated class: treat the bracket as a literal.
                source += "\\["

            default:
                source += NSRegularExpression.escapedPattern(for: String(characters[index]))
            }
            index += 1
        }

        return source + "$"
    }
}

/// Directory walking shared by `glob` and `grep`.
enum WorkspaceWalker {
    /// Skipped wholesale. These are almost never what a search is looking for,
    /// and on a phone the time spent descending into them is very noticeable.
    static let skippedDirectories: Set<String> = [
        ".git", ".svn", "node_modules", "Pods", ".build", "DerivedData",
        ".swiftpm", "build", "__pycache__", ".venv", "venv", ".next", "dist",
    ]

    static let maxFilesScanned = 20_000

    /// Enumerates regular files under `root`, yielding workspace-relative paths.
    static func files(
        under root: URL,
        workspace: WorkspacePath,
        includeHidden: Bool = false
    ) -> [(url: URL, relativePath: String)] {
        let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: options
        ) else { return [] }

        var results: [(URL, String)] = []
        for case let url as URL in enumerator {
            if results.count >= maxFilesScanned { break }

            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                if skippedDirectories.contains(url.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            results.append((url, workspace.displayPath(for: url)))
        }
        return results
    }
}

// MARK: - glob

public struct GlobTool: Tool {
    public let name = "glob"
    public var isReadOnly: Bool { true }

    public let description = """
        Find files by name pattern. Reach for this when you know roughly what a \
        file is called but not where it lives. Patterns are shell-style: `*` \
        matches within one path segment, `**/` crosses directories, so use \
        `**/*.swift` to search recursively and `*.md` for the top level only. \
        Results are newest-first. Build folders and `.git` are skipped.
        """

    public var inputSchema: JSONValue {
        Schema.object(
            properties: [
                "pattern": Schema.string("Glob pattern, e.g. '**/*.swift' or 'notes/*.md'."),
                "path": Schema.string("Directory to search under. Defaults to the workspace root."),
            ],
            required: ["pattern"]
        )
    }

    public init() {}

    private static let resultLimit = 200

    public func approvalSummary(for input: JSONValue) -> String {
        "Find files matching \(input.optionalString("pattern") ?? "a pattern")"
    }

    public func execute(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let pattern = try input.requiredString("pattern")
        let searchRoot = try context.workspace.resolve(input.optionalString("path") ?? ".")
        let display = context.workspace.displayPath(for: searchRoot)

        let info = try FileToolSupport.attributes(of: searchRoot)
        guard info.exists else { throw WorkspaceError.notFound(display) }
        guard info.isDirectory else { throw WorkspaceError.notADirectory(display) }

        let glob: GlobPattern
        do {
            glob = try GlobPattern(pattern)
        } catch {
            return .failure("'\(pattern)' is not a usable glob pattern.")
        }

        // Match against the path relative to the search root, so a pattern like
        // `*.md` means "in this directory" regardless of where the workspace is.
        let rootPrefix = display == "." ? "" : display + "/"
        let matches = WorkspaceWalker.files(under: searchRoot, workspace: context.workspace)
            .filter { entry in
                let relative = entry.relativePath.hasPrefix(rootPrefix)
                    ? String(entry.relativePath.dropFirst(rootPrefix.count))
                    : entry.relativePath
                return glob.matches(relative)
            }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhsDate = (try? rhs.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhsDate > rhsDate
            }

        guard !matches.isEmpty else {
            return ToolOutput("No files match '\(pattern)' under \(display).")
        }

        var lines = matches.prefix(Self.resultLimit).map(\.relativePath)
        if matches.count > Self.resultLimit {
            lines.append("… \(matches.count - Self.resultLimit) more matches not shown.")
        }
        return ToolOutput(lines.joined(separator: "\n").truncatedForModel())
    }
}

// MARK: - grep

public struct GrepTool: Tool {
    public let name = "grep"
    public var isReadOnly: Bool { true }

    public let description = """
        Search file contents with a regular expression. Use this to locate code or \
        text when you don't know which file holds it — it is far cheaper than \
        reading files one by one. Returns `path:line: text` for each hit. Binary \
        files, build folders and files over 5 MB are skipped.
        """

    public var inputSchema: JSONValue {
        Schema.object(
            properties: [
                "pattern": Schema.string("Regular expression to search for (ICU syntax)."),
                "path": Schema.string("Directory or file to search. Defaults to the workspace root."),
                "glob": Schema.string("Only search files matching this glob, e.g. '**/*.swift'."),
                "case_insensitive": Schema.boolean("Ignore case. Defaults to false."),
                "max_results": Schema.integer("Maximum matches to return. Defaults to 100."),
            ],
            required: ["pattern"]
        )
    }

    public init() {}

    private static let maxFileBytes = 5 * 1024 * 1024
    private static let maxLineLength = 240

    public func approvalSummary(for input: JSONValue) -> String {
        "Search for \(input.optionalString("pattern") ?? "a pattern")"
    }

    public func execute(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let pattern = try input.requiredString("pattern")
        let caseInsensitive = input.optionalBool("case_insensitive", default: false)
        let maxResults = max(1, min(input.optionalInt("max_results") ?? 100, 1000))
        let target = try context.workspace.resolve(input.optionalString("path") ?? ".")
        let display = context.workspace.displayPath(for: target)

        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(
                pattern: pattern,
                options: caseInsensitive ? [.caseInsensitive] : []
            )
        } catch {
            return .failure("'\(pattern)' is not a valid regular expression: \(error.localizedDescription)")
        }

        var globFilter: GlobPattern?
        if let globPattern = input.optionalString("glob") {
            globFilter = try? GlobPattern(globPattern)
            if globFilter == nil {
                return .failure("'\(globPattern)' is not a usable glob pattern.")
            }
        }

        let info = try FileToolSupport.attributes(of: target)
        guard info.exists else { throw WorkspaceError.notFound(display) }

        let candidates: [(url: URL, relativePath: String)] = info.isDirectory
            ? WorkspaceWalker.files(under: target, workspace: context.workspace)
            : [(target, display)]

        var lines: [String] = []
        var filesWithMatches = 0
        var truncated = false

        for candidate in candidates {
            if lines.count >= maxResults { truncated = true; break }
            if let globFilter, !globFilter.matches(candidate.relativePath) { continue }

            let attributes = try? FileToolSupport.attributes(of: candidate.url)
            guard let attributes, attributes.size <= Self.maxFileBytes else { continue }
            guard let data = try? Data(contentsOf: candidate.url),
                  !FileToolSupport.looksBinary(data),
                  let text = String(data: data, encoding: .utf8)
            else { continue }

            var matchedThisFile = false
            for (offset, line) in text.components(separatedBy: "\n").enumerated() {
                if lines.count >= maxResults { truncated = true; break }
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                guard regex.firstMatch(in: line, options: [], range: range) != nil else { continue }

                let trimmed = line.count > Self.maxLineLength
                    ? String(line.prefix(Self.maxLineLength)) + "…"
                    : line
                lines.append("\(candidate.relativePath):\(offset + 1): \(trimmed)")
                matchedThisFile = true
            }
            if matchedThisFile { filesWithMatches += 1 }
        }

        guard !lines.isEmpty else {
            return ToolOutput("No matches for /\(pattern)/ under \(display).")
        }

        var header = "\(lines.count) match\(lines.count == 1 ? "" : "es") in \(filesWithMatches) file\(filesWithMatches == 1 ? "" : "s"):"
        if truncated {
            header += " (stopped at the \(maxResults)-result limit — narrow the pattern or pass max_results)"
        }
        return ToolOutput(([header] + lines).joined(separator: "\n").truncatedForModel())
    }
}
