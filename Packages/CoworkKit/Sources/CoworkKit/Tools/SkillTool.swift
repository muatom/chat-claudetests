import Foundation

/// Fetches the body of a skill on demand.
///
/// The system prompt carries only each skill's name and description; this is the
/// second half of progressive disclosure. Twenty skills cost a few hundred
/// prompt tokens instead of tens of thousands, and the full instructions arrive
/// only for the one skill a task actually needs.
public struct LoadSkillTool: Tool {
    public let name = "load_skill"
    public var isReadOnly: Bool { true }

    public let description = """
        Load the full instructions for one of the skills listed in your system \
        prompt. Call this as soon as a task matches a skill's description, before \
        planning the work — the skill body usually changes how the task should be \
        approached, so reading it afterwards wastes the effort.
        """

    public var inputSchema: JSONValue {
        Schema.object(
            properties: [
                "name": Schema.string("Skill name exactly as listed in the system prompt."),
            ],
            required: ["name"]
        )
    }

    public init() {}

    public func approvalSummary(for input: JSONValue) -> String {
        "Load skill '\(input.optionalString("name") ?? "?")'"
    }

    public func execute(_ input: JSONValue, context: ToolContext) async throws -> ToolOutput {
        let requested = try input.requiredString("name")

        guard let skill = context.skills.skill(named: requested) else {
            let available = context.skills.skills.map(\.name)
            guard !available.isEmpty else {
                return .failure("There are no skills installed in this workspace.")
            }
            return .failure(
                "No skill named '\(requested)'. Available: \(available.joined(separator: ", "))."
            )
        }

        var sections = ["# Skill: \(skill.name)", skill.body]
        if !skill.attachments.isEmpty {
            sections.append(
                "Files bundled with this skill (read them with read_file if the "
                    + "instructions above refer to them):\n"
                    + skill.attachments.map { "- \($0)" }.joined(separator: "\n")
            )
        }
        return ToolOutput(sections.joined(separator: "\n\n").truncatedForModel())
    }
}
