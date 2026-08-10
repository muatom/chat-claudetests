import Foundation

/// A folder of instructions the agent can pull in when a task calls for it.
public struct Skill: Sendable, Hashable, Identifiable {
    public var id: String { name }
    public var name: String
    public var description: String
    /// Workspace-relative path of the skill directory.
    public var path: String
    /// `SKILL.md` with the frontmatter stripped.
    public var body: String
    /// Other files shipped alongside `SKILL.md`, workspace-relative.
    public var attachments: [String]

    public init(name: String, description: String, path: String, body: String, attachments: [String] = []) {
        self.name = name
        self.description = description
        self.path = path
        self.body = body
        self.attachments = attachments
    }
}

/// The skills available in the current workspace.
///
/// Only each skill's *name and description* go into the system prompt. The body
/// is fetched on demand through the `load_skill` tool — progressive disclosure,
/// so twenty skills cost a few hundred tokens instead of tens of thousands.
public struct SkillCatalog: Sendable {
    public let skills: [Skill]

    public init(skills: [Skill] = []) {
        self.skills = skills.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public static let empty = SkillCatalog()

    public func skill(named name: String) -> Skill? {
        skills.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    public var isEmpty: Bool { skills.isEmpty }

    /// The compact listing injected into the system prompt.
    public var promptListing: String {
        skills.map { "- \($0.name): \($0.description)" }.joined(separator: "\n")
    }
}

/// Finds and parses skills on disk.
public enum SkillLoader {
    /// Skills live directly under this folder in the workspace.
    public static let directoryName = "Skills"

    /// Scans `<workspace>/Skills/<name>/SKILL.md`.
    ///
    /// One level deep only, matching how skills are laid out elsewhere. A
    /// malformed skill is skipped rather than failing the scan — a typo in one
    /// `SKILL.md` should not take the others down with it.
    public static func load(from workspace: WorkspacePath) -> SkillCatalog {
        let fileManager = FileManager.default
        guard let root = try? workspace.resolve(directoryName) else { return .empty }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: WorkspacePath.fsPath(root), isDirectory: &isDirectory),
              isDirectory.boolValue,
              let entries = try? fileManager.contentsOfDirectory(
                  at: root,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              )
        else { return .empty }

        let skills = entries.compactMap { entry -> Skill? in
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                return nil
            }
            return loadSkill(at: entry, workspace: workspace)
        }
        return SkillCatalog(skills: skills)
    }

    private static func loadSkill(at directory: URL, workspace: WorkspacePath) -> Skill? {
        let manifest = directory.appendingPathComponent("SKILL.md")
        guard let raw = try? String(contentsOf: manifest, encoding: .utf8) else { return nil }

        let (frontmatter, body) = splitFrontmatter(raw)
        let fallbackName = directory.lastPathComponent
        let name = frontmatter["name"] ?? fallbackName
        let description = frontmatter["description"] ?? "No description provided."

        let attachments = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ))?
            .filter { $0.lastPathComponent != "SKILL.md" }
            .map { workspace.displayPath(for: $0) }
            .sorted() ?? []

        return Skill(
            name: name,
            description: description,
            path: workspace.displayPath(for: directory),
            body: body.trimmingCharacters(in: .whitespacesAndNewlines),
            attachments: attachments
        )
    }

    /// Splits a leading `---` fenced block into key/value pairs.
    ///
    /// Deliberately not a YAML parser: it handles `key: value` with optional
    /// surrounding quotes, which is the whole of the frontmatter contract, and
    /// ignores anything it doesn't understand.
    static func splitFrontmatter(_ text: String) -> (frontmatter: [String: String], body: String) {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            return ([:], text)
        }

        var frontmatter: [String: String] = [:]
        var bodyStart = lines.count

        for index in 1..<lines.count {
            let line = lines[index]
            if line.trimmingCharacters(in: .whitespaces) == "---" {
                bodyStart = index + 1
                break
            }
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<separator].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty { frontmatter[key] = value }
        }

        let body = bodyStart < lines.count
            ? lines[bodyStart...].joined(separator: "\n")
            : ""
        return (frontmatter, body)
    }

    /// Copies the starter skills shipped in the app bundle into the workspace,
    /// once, without ever clobbering a skill the user has edited.
    @discardableResult
    public static func seedBundledSkills(from bundleSkillsURL: URL, into workspace: WorkspacePath) -> [String] {
        let fileManager = FileManager.default
        guard let destinationRoot = try? workspace.resolve(directoryName) else { return [] }

        var seeded: [String] = []
        do {
            try fileManager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
            let entries = try fileManager.contentsOfDirectory(
                at: bundleSkillsURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            for entry in entries {
                guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let destination = destinationRoot.appendingPathComponent(entry.lastPathComponent, isDirectory: true)
                // Existing skills win: the user may have edited them.
                guard !fileManager.fileExists(atPath: WorkspacePath.fsPath(destination)) else { continue }
                try fileManager.copyItem(at: entry, to: destination)
                seeded.append(entry.lastPathComponent)
            }
        } catch {
            // Seeding is a convenience. A failure here must never block launch.
        }
        return seeded
    }
}
