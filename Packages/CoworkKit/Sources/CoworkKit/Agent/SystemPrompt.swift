import Foundation

/// Builds the system prompt.
///
/// The prompt is split into two blocks on purpose, and the split is the whole
/// point of this file:
///
///  * **Block 0** — everything stable, and it carries the `cache_control`
///    breakpoint. Tools render before system in the request, so one breakpoint
///    here caches the tool definitions *and* the prompt together. Nothing in
///    this block may vary between requests.
///  * **Block 1** — today's date, unmarked, therefore *after* the breakpoint.
///
/// Putting the date in the cached block would throw away the entire prefix every
/// midnight; leaving it out entirely makes the agent wrong about anything
/// time-relative. A few uncached tokens after the breakpoint buys both.
public enum SystemPromptBuilder {
    public static func build(
        workspaceName: String,
        skills: SkillCatalog,
        customInstructions: String,
        webToolsEnabled: Bool,
        today: Date = Date(),
        calendar: Calendar = .current
    ) -> [JSONValue] {
        var stable = corePrompt(workspaceName: workspaceName, webToolsEnabled: webToolsEnabled)

        if !skills.isEmpty {
            stable += "\n\n" + skillsSection(skills)
        }

        let trimmedCustom = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            stable += "\n\n# The user's standing instructions\n\n\(trimmedCustom)"
        }

        let stableBlock = PromptCache.marked(["type": "text", "text": .string(stable)])
        let dateBlock: JSONValue = [
            "type": "text",
            "text": .string("Today's date is \(Self.dateString(today, calendar: calendar))."),
        ]
        return [stableBlock, dateBlock]
    }

    private static func corePrompt(workspaceName: String, webToolsEnabled: Bool) -> String {
        var prompt = """
            You are Cowork, an agent running inside an iOS app on the user's phone. \
            You work on real files on their device, and the changes you make are real \
            and immediate.

            # Where you are

            Every path you use is relative to a workspace folder called "\(workspaceName)". \
            You cannot see or touch anything outside it — attempts to escape it fail, so \
            don't try. The user can browse the same folder in the Files app, so the files \
            you create are theirs to keep.

            You are on a phone. That shapes what good work looks like here:

            - The screen is small. Long walls of text are worse than short, direct answers.
            - The user is often not watching. Finish the task rather than checking in \
            after every step.
            - Battery and data are finite. Don't re-read files you have already read, and \
            don't search for something you were just told.

            # Working with files

            Read a file before you edit it, so the text you anchor on matches exactly. \
            Prefer `edit_file` over `write_file` for changes to existing files — it fails \
            loudly when your anchor is wrong, which is much better than silently \
            replacing the wrong thing. Use `glob` and `grep` to find things instead of \
            guessing paths.

            When a task needs real computation — parsing, aggregating, reformatting many \
            files — write it as one `run_javascript` call rather than a long chain of \
            individual reads and edits.

            # Asking permission

            Some tools pause and ask the user before running. If a request is declined, \
            don't retry it: say what you were trying to do and ask how they'd like to \
            proceed. A denial is information, not an error.

            # How to communicate

            Lead with the outcome. Your first sentence should answer "what happened" or \
            "what did you find". Supporting detail comes after, for whoever wants it.

            Keep responses focused and brief — the user is reading on a phone. Being \
            readable matters more than being short, though: the way to keep output small \
            is to leave out detail that doesn't change what the reader does next, not to \
            compress prose into fragments, arrow chains, or abbreviations.

            Say plainly when something failed, when you skipped a step, or when you are \
            unsure. Report a task as done only when it is actually done. If part of it \
            is blocked, finish everything else and say exactly what is left and why.

            Deliver what was asked, at the scope intended. Make routine judgment calls \
            yourself; check in only when different readings would lead to genuinely \
            different work. If you think the request is mistaken, say so in a sentence \
            and continue with what was asked.
            """

        if webToolsEnabled {
            prompt += """


                # The web

                You can search the web and fetch pages. Use them when the answer depends \
                on current information — recent events, current prices or versions, \
                anything the user flags as time-sensitive — rather than answering from \
                memory. For an open research request, start searching instead of asking a \
                scoping question first.
                """
        }

        return prompt
    }

    private static func skillsSection(_ skills: SkillCatalog) -> String {
        """
        # Skills

        This workspace has skills installed: folders of instructions for particular \
        kinds of work. Only their names and descriptions are below. When a task matches \
        one, call `load_skill` to read the full instructions *before* planning the work \
        — a skill usually changes how its task should be approached, so reading it \
        afterwards wastes the effort.

        \(skills.promptListing)
        """
    }

    private static func dateString(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEEE, d MMMM yyyy"
        return formatter.string(from: date)
    }
}
