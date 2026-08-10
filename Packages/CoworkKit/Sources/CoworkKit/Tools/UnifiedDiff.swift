import Foundation

/// Renders a single-hunk unified diff for an `edit_file` result.
///
/// This is not a general diff algorithm — no LCS, no multi-hunk output. It is
/// built for exactly one case: a targeted string replacement, where the changed
/// region is contiguous and what matters is showing it in context. Trimming the
/// common prefix and suffix gets that exactly right at a fraction of the cost.
///
/// The output goes into the tool result, so the model sees the change it made as
/// well as the user — one artefact, two audiences.
public enum UnifiedDiff {
    public static func make(
        before: String,
        after: String,
        path: String,
        contextLines: Int = 3
    ) -> String {
        let beforeLines = before.components(separatedBy: "\n")
        let afterLines = after.components(separatedBy: "\n")

        guard beforeLines != afterLines else { return "" }

        // Longest identical run at the start.
        var prefix = 0
        while prefix < beforeLines.count,
              prefix < afterLines.count,
              beforeLines[prefix] == afterLines[prefix] {
            prefix += 1
        }

        // Longest identical run at the end, without overlapping the prefix.
        var suffix = 0
        while suffix < beforeLines.count - prefix,
              suffix < afterLines.count - prefix,
              beforeLines[beforeLines.count - 1 - suffix] == afterLines[afterLines.count - 1 - suffix] {
            suffix += 1
        }

        let removed = Array(beforeLines[prefix..<(beforeLines.count - suffix)])
        let added = Array(afterLines[prefix..<(afterLines.count - suffix)])

        let contextStart = Swift.max(0, prefix - contextLines)
        let leadingContext = Array(beforeLines[contextStart..<prefix])
        let trailingEnd = Swift.min(beforeLines.count, beforeLines.count - suffix + contextLines)
        let trailingContext = Array(beforeLines[(beforeLines.count - suffix)..<trailingEnd])

        var lines: [String] = []
        lines.append("--- \(path)")
        lines.append("+++ \(path)")
        lines.append(
            "@@ -\(contextStart + 1),\(leadingContext.count + removed.count + trailingContext.count)"
                + " +\(contextStart + 1),\(leadingContext.count + added.count + trailingContext.count) @@"
        )
        lines.append(contentsOf: leadingContext.map { " \($0)" })
        lines.append(contentsOf: removed.map { "-\($0)" })
        lines.append(contentsOf: added.map { "+\($0)" })
        lines.append(contentsOf: trailingContext.map { " \($0)" })

        return lines.joined(separator: "\n")
    }
}

extension String {
    /// Caps tool output so one oversized file can't eat the context window.
    func truncatedForModel(limit: Int = 60_000) -> String {
        guard count > limit else { return self }
        let kept = prefix(limit)
        let dropped = count - limit
        return String(kept) + "\n\n… output truncated: \(dropped) more characters. "
            + "Narrow the request (use offset/limit, grep, or a more specific path)."
    }
}
