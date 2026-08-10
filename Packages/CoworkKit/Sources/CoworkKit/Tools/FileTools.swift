import Foundation

// Shared helpers for the filesystem tools.
enum FileToolSupport {
    static func attributes(of url: URL) throws -> (exists: Bool, isDirectory: Bool, size: Int) {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: WorkspacePath.fsPath(url),
            isDirectory: &isDirectory
        )
        guard exists else { return (false, false, 0) }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return (true, isDirectory.boolValue, size)
    }

    /// A NUL byte in the first 8 KB is the standard cheap test for "not text".
    static func looksBinary(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }

    static func readText(at url: URL, displayPath: String) throws -> String {
        let info = try attributes(of: url)
        guard info.exists else { throw WorkspaceError.notFound(displayPath) }
        guard !info.isDirectory else { throw WorkspaceError.notAFile(displayPath) }
        guard info.size <= WorkspacePath.maxReadBytes else {
            throw WorkspaceError.fileTooLarge(
                path: displayPath,
                bytes: info.size,
                limit: WorkspacePath.maxReadBytes
            )
        }

        let data = try Data(contentsOf: url)
        guard !looksBinary(data), let text = String(data: data, encoding: .utf8) else {
            throw WorkspaceError.notTextFile(displayPath)
        }
        return text
    }

    static func byteCountDescription(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

// MARK: - read_file

public struct ReadFileTool: Tool {
    public let name = "read_file"
    public var isReadOnly: Bool { true }

    public let description = """
        Read a text file from the workspace. Use this before editing any file, and \
        whenever the user refers to a file's contents. Returns the file with line \
        numbers so you can quote exact lines back. For very large files pass \
        `offset` and `limit` rather than reading the whole thing. Binary files are \
        rejected — use `run_javascript` if you need to inspect bytes.
        """

    public var inputSchema: JSONValue {
        Schema.object(
            properties: [
                "path": Schema.string("Workspace-relative path, e.g. 'notes.md' or 'src/main.swift'."),
                "offset": Schema.integer("1-based line number to start from. Defaults to the first line."),
                "limit": Schema.integer("How many lines to return. Defaults to 2000."),
            ],
            required: ["path"]
        )
    }

    public init() {}

    public func approvalSummary(for input: JSONValue) -> String {
        "Read \(input.optionalString("path") ?? "a file")"
    }

    public func execute(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let rawPath = try input.requiredString("path")
        let url = try context.workspace.resolve(rawPath)
        let display = context.workspace.displayPath(for: url)
        let text = try FileToolSupport.readText(at: url, displayPath: display)

        let allLines = text.components(separatedBy: "\n")
        let offset = max(1, input.optionalInt("offset") ?? 1)
        let limit = max(1, input.optionalInt("limit") ?? 2000)

        guard offset <= allLines.count else {
            return ToolOutput(
                "\(display) has \(allLines.count) lines; offset \(offset) is past the end."
            )
        }

        let start = offset - 1
        let end = min(allLines.count, start + limit)
        let numbered = (start..<end)
            .map { String(format: "%6d→%@", $0 + 1, allLines[$0]) }
            .joined(separator: "\n")

        var result = numbered
        if end < allLines.count {
            result += "\n\n… \(allLines.count - end) more lines. Re-read with offset: \(end + 1)."
        }
        if result.isEmpty {
            result = "(\(display) is empty)"
        }
        return ToolOutput(result.truncatedForModel())
    }
}

// MARK: - write_file

public struct WriteFileTool: Tool {
    public let name = "write_file"
    public var isReadOnly: Bool { false }

    public let description = """
        Create a file, or replace one entirely. Creates parent directories as \
        needed. Use this for new files and for wholesale rewrites; to change part \
        of an existing file use `edit_file` instead, which is safer because it \
        fails loudly if the text you expected isn't there.
        """

    public var inputSchema: JSONValue {
        Schema.object(
            properties: [
                "path": Schema.string("Workspace-relative path to write."),
                "content": Schema.string("The complete new contents of the file."),
            ],
            required: ["path", "content"]
        )
    }

    public init() {}

    public func approvalSummary(for input: JSONValue) -> String {
        let path = input.optionalString("path") ?? "a file"
        let bytes = (input.optionalString("content") ?? "").utf8.count
        return "Write \(FileToolSupport.byteCountDescription(bytes)) to \(path)"
    }

    public func execute(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let rawPath = try input.requiredString("path")
        let content = try input.requiredString("content")
        let url = try context.workspace.resolve(rawPath)
        let display = context.workspace.displayPath(for: url)

        let existing = try FileToolSupport.attributes(of: url)
        guard !existing.isDirectory else { throw WorkspaceError.notAFile(display) }

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // Atomic so an interrupted write can't leave a half-file behind.
        try Data(content.utf8).write(to: url, options: .atomic)

        let bytes = FileToolSupport.byteCountDescription(content.utf8.count)
        if existing.exists {
            return ToolOutput(
                "Replaced \(display) (was \(FileToolSupport.byteCountDescription(existing.size)), now \(bytes))."
            )
        }
        return ToolOutput("Created \(display) (\(bytes)).")
    }
}

// MARK: - edit_file

public struct EditFileTool: Tool {
    public let name = "edit_file"
    public var isReadOnly: Bool { false }

    public let description = """
        Replace an exact string in a file. Read the file first so `old_string` \
        matches byte for byte, including indentation. The edit fails if \
        `old_string` appears zero times, or more than once without \
        `replace_all` — that failure is deliberate, it means your anchor was \
        ambiguous and you should include more surrounding context. Returns a diff \
        of what changed.
        """

    public var inputSchema: JSONValue {
        Schema.object(
            properties: [
                "path": Schema.string("Workspace-relative path of the file to edit."),
                "old_string": Schema.string("Exact text to replace, including whitespace."),
                "new_string": Schema.string("Replacement text. Use an empty string to delete."),
                "replace_all": Schema.boolean("Replace every occurrence instead of requiring exactly one. Defaults to false."),
            ],
            required: ["path", "old_string", "new_string"]
        )
    }

    public init() {}

    public func approvalSummary(for input: JSONValue) -> String {
        "Edit \(input.optionalString("path") ?? "a file")"
    }

    public func execute(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let rawPath = try input.requiredString("path")
        let oldString = try input.requiredString("old_string")
        let newString = try input.requiredString("new_string")
        let replaceAll = input.optionalBool("replace_all", default: false)

        guard !oldString.isEmpty else {
            throw ToolInputError.invalidValue(
                parameter: "old_string",
                reason: "it cannot be empty — use write_file to create or replace a whole file"
            )
        }
        guard oldString != newString else {
            throw ToolInputError.invalidValue(
                parameter: "new_string",
                reason: "it is identical to old_string, so the edit would do nothing"
            )
        }

        let url = try context.workspace.resolve(rawPath)
        let display = context.workspace.displayPath(for: url)
        let before = try FileToolSupport.readText(at: url, displayPath: display)

        let occurrences = before.components(separatedBy: oldString).count - 1
        guard occurrences > 0 else {
            return .failure(
                "No match in \(display). The text was not found — read the file again and copy "
                    + "the exact text, including indentation and line breaks."
            )
        }
        guard occurrences == 1 || replaceAll else {
            return .failure(
                "Found \(occurrences) matches in \(display), so the edit is ambiguous. Include more "
                    + "surrounding context to make old_string unique, or pass replace_all: true to "
                    + "change all \(occurrences)."
            )
        }

        let after: String
        if replaceAll {
            after = before.replacingOccurrences(of: oldString, with: newString)
        } else {
            guard let range = before.range(of: oldString) else {
                return .failure("No match in \(display).")
            }
            after = before.replacingCharacters(in: range, with: newString)
        }

        try Data(after.utf8).write(to: url, options: .atomic)

        let diff = UnifiedDiff.make(before: before, after: after, path: display)
        let headline = replaceAll && occurrences > 1
            ? "Edited \(display) — replaced all \(occurrences) occurrences."
            : "Edited \(display)."
        return ToolOutput((diff.isEmpty ? headline : "\(headline)\n\n\(diff)").truncatedForModel())
    }
}

// MARK: - list_dir

public struct ListDirectoryTool: Tool {
    public let name = "list_dir"
    public var isReadOnly: Bool { true }

    public let description = """
        List the contents of a directory in the workspace. Call this when you need \
        to know what exists before reading or writing — it is cheaper than guessing \
        a path and handling the failure. Pass no path to list the workspace root.
        """

    public var inputSchema: JSONValue {
        Schema.object(
            properties: [
                "path": Schema.string("Workspace-relative directory. Defaults to the workspace root."),
                "include_hidden": Schema.boolean("Include dot-files. Defaults to false."),
            ]
        )
    }

    public init() {}

    private static let entryLimit = 500

    public func approvalSummary(for input: JSONValue) -> String {
        "List \(input.optionalString("path") ?? "the workspace root")"
    }

    public func execute(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let rawPath = input.optionalString("path") ?? "."
        let includeHidden = input.optionalBool("include_hidden", default: false)
        let url = try context.workspace.resolve(rawPath)
        let display = context.workspace.displayPath(for: url)

        let info = try FileToolSupport.attributes(of: url)
        guard info.exists else { throw WorkspaceError.notFound(display) }
        guard info.isDirectory else { throw WorkspaceError.notADirectory(display) }

        let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
        let entries = try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: options
        )

        guard !entries.isEmpty else { return ToolOutput("\(display) is empty.") }

        // Directories first, then files, each alphabetically — the ordering
        // people expect when scanning a listing.
        let described = entries
            .map { entry -> (isDirectory: Bool, name: String, line: String) in
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDirectory = values?.isDirectory ?? false
                let name = entry.lastPathComponent
                if isDirectory {
                    return (true, name, "\(name)/")
                }
                let size = FileToolSupport.byteCountDescription(values?.fileSize ?? 0)
                return (false, name, "\(name)  (\(size))")
            }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }

        var lines = described.prefix(Self.entryLimit).map(\.line)
        if described.count > Self.entryLimit {
            lines.append("… \(described.count - Self.entryLimit) more entries not shown.")
        }

        return ToolOutput("\(display):\n" + lines.joined(separator: "\n"))
    }
}
