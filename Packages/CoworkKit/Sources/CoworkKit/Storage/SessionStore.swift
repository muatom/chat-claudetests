import Foundation

/// Persists conversations as plain JSON files.
///
/// Chosen over SwiftData on purpose: no schema migrations to get wrong as the
/// content-block shapes evolve, and a conversation stays a readable file the
/// user can export, diff, or hand to another tool.
///
/// Each session is two files — `<uuid>.json` for the conversation and
/// `<uuid>.meta.json` for the list-screen header. The sidecar means opening the
/// session list decodes a few hundred bytes per row instead of a whole
/// transcript, and there is no central index file to corrupt.
public final class SessionStore: @unchecked Sendable {
    private let directory: URL
    private let fileManager = FileManager.default
    /// Serialises writes so a save from a finishing agent run can't interleave
    /// with one from the UI.
    private let queue = DispatchQueue(label: "com.example.cowork.sessionstore")

    public init(directory: URL? = nil) throws {
        if let directory {
            self.directory = directory
        } else {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            self.directory = support.appendingPathComponent("Sessions", isDirectory: true)
        }
        try fileManager.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    // MARK: - Reading

    /// Session headers, newest first. Unreadable files are skipped rather than
    /// failing the whole list — one bad file shouldn't hide every conversation.
    public func summaries() -> [SessionSummary] {
        queue.sync {
            guard let names = try? fileManager.contentsOfDirectory(atPath: WorkspacePath.fsPath(directory)) else {
                return []
            }
            let decoder = JSONDecoder()
            return names
                .filter { $0.hasSuffix(".meta.json") }
                .compactMap { name -> SessionSummary? in
                    let url = directory.appendingPathComponent(name)
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return try? decoder.decode(SessionSummary.self, from: data)
                }
                .sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    public func load(_ id: UUID) throws -> ChatSession {
        try queue.sync {
            let data = try Data(contentsOf: sessionURL(id))
            return try JSONDecoder().decode(ChatSession.self, from: data)
        }
    }

    // MARK: - Writing

    public func save(_ session: ChatSession) throws {
        var copy = session
        copy.updatedAt = Date()
        if copy.title == "New session" || copy.title.isEmpty {
            copy.title = copy.derivedTitle()
        }

        try queue.sync {
            let encoder = JSONEncoder()
            // Atomic writes so a crash mid-save can't leave a truncated session.
            try encoder.encode(copy).write(to: sessionURL(copy.id), options: .atomic)
            try encoder.encode(copy.summary).write(to: metaURL(copy.id), options: .atomic)
        }
    }

    public func delete(_ id: UUID) throws {
        try queue.sync {
            try? fileManager.removeItem(at: sessionURL(id))
            try? fileManager.removeItem(at: metaURL(id))
        }
    }

    public func deleteAll() throws {
        for summary in summaries() {
            try delete(summary.id)
        }
    }

    // MARK: - Paths

    private func sessionURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    private func metaURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).meta.json")
    }
}
