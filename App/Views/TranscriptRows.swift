import SwiftUI
import CoworkKit

// MARK: - User

struct UserMessageRow: View {
    let text: String

    var body: some View {
        HStack {
            Spacer(minLength: 40)
            Text(text)
                .font(.body)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }
}

// MARK: - Assistant

struct AssistantMessageRow: View {
    let text: String

    var body: some View {
        MarkdownView(text: text)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Reasoning, collapsed by default.
///
/// Worth showing at all because `display: "summarized"` is requested explicitly —
/// with the API default the block would stream in empty and this row would be a
/// permanently empty disclosure.
struct ThinkingRow: View {
    let text: String
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        } label: {
            Label("Thinking", systemImage: "brain")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Tools

struct ToolCallRow: View {
    let name: String
    let input: JSONValue
    let result: ToolResultView?

    @State private var isExpanded = false

    private var isRunning: Bool { result == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: Self.icon(for: name))
                        .font(.caption)
                        .foregroundStyle(iconColor)
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .font(.caption.weight(.semibold).monospaced())
                        Text(headline)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if isRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Input")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    CodeBlockView(language: "json", code: input.prettyString())

                    if let result {
                        Text(result.isError ? "Error" : "Result")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(result.isError ? Color.red : .secondary)
                        ToolResultBody(text: result.text, isError: result.isError)
                    }
                }
            } else if let result, result.isError {
                // A failure stays visible without expanding — it usually explains
                // whatever the model does next.
                Text(result.text)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var iconColor: Color {
        if let result, result.isError { return .red }
        return isRunning ? .secondary : .accentColor
    }

    private var headline: String {
        if let path = input["path"]?.stringValue { return path }
        if let pattern = input["pattern"]?.stringValue { return pattern }
        if let skill = input["name"]?.stringValue { return skill }
        if let code = input["code"]?.stringValue {
            return code.split(separator: "\n").first.map(String.init) ?? "script"
        }
        return isRunning ? "running…" : "done"
    }

    static func icon(for name: String) -> String {
        switch name {
        case "read_file": return "doc.text"
        case "write_file": return "square.and.pencil"
        case "edit_file": return "pencil.line"
        case "list_dir": return "folder"
        case "glob": return "doc.text.magnifyingglass"
        case "grep": return "text.magnifyingglass"
        case "run_javascript": return "curlybraces"
        case "load_skill": return "book"
        default: return "wrench.and.screwdriver"
        }
    }
}

/// Renders a tool result, switching to diff styling when it looks like one.
struct ToolResultBody: View {
    let text: String
    let isError: Bool

    var body: some View {
        if !isError, DiffView.looksLikeDiff(text) {
            DiffView(text: text)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(isError ? Color.red : .primary)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(Color(.tertiarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

/// Colourises a unified diff.
///
/// `edit_file` returns its diff inside the tool result rather than as separate
/// UI state, so the model and the user look at exactly the same artefact. This
/// only has to spot it and colour it.
struct DiffView: View {
    let text: String

    static func looksLikeDiff(_ text: String) -> Bool {
        text.components(separatedBy: "\n").contains { $0.hasPrefix("@@ ") }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(color(for: line))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(background(for: line))
                }
            }
            .textSelection(.enabled)
        }
        .background(Color(.tertiarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func color(for line: String) -> Color {
        if line.hasPrefix("@@") { return .purple }
        if line.hasPrefix("+++") || line.hasPrefix("---") { return .secondary }
        if line.hasPrefix("+") { return .green }
        if line.hasPrefix("-") { return .red }
        return .primary
    }

    private func background(for line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") { return .clear }
        if line.hasPrefix("+") { return Color.green.opacity(0.12) }
        if line.hasPrefix("-") { return Color.red.opacity(0.12) }
        return .clear
    }
}

// MARK: - Web

struct WebActivityRow: View {
    let icon: String
    let label: String
    let detail: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(label)
                .font(.caption.weight(.medium))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct WebResultsRow: View {
    let links: [WebResultLink]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(links.prefix(8)) { link in
                if let url = URL(string: link.url) {
                    Link(destination: url) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "link")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(link.title)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(2)
                                Text(url.host() ?? link.url)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            if links.count > 8 {
                Text("+ \(links.count - 8) more sources")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Notices

struct NoticeRow: View {
    let notice: SessionNotice

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            Text(notice.text)
                .font(.caption)
                .foregroundStyle(tint)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(tint.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var icon: String {
        switch notice.kind {
        case .error: return "exclamationmark.triangle"
        case .refusal: return "hand.raised"
        case .cancelled: return "stop.circle"
        case .info: return "info.circle"
        case .compacted: return "arrow.down.right.and.arrow.up.left"
        case .permissionDenied: return "lock"
        }
    }

    private var tint: Color {
        switch notice.kind {
        case .error: return .red
        case .refusal, .permissionDenied: return .orange
        case .cancelled, .info, .compacted: return .secondary
        }
    }
}

// MARK: - Approval

struct ApprovalCard: View {
    let request: PermissionRequest
    let onDecision: (PermissionDecision) -> Void

    @State private var showDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.orange)
                Text("Permission needed")
                    .font(.subheadline.weight(.semibold))
            }

            Text(request.summary)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)

            DisclosureGroup("Details", isExpanded: $showDetails) {
                CodeBlockView(language: "json", code: request.details)
                    .padding(.top, 4)
            }
            .font(.caption)
            .tint(.secondary)

            HStack(spacing: 8) {
                Button("Deny") { onDecision(.deny(reason: nil)) }
                    .buttonStyle(.bordered)
                    .tint(.red)

                Spacer(minLength: 0)

                Button("Allow once") { onDecision(.allowOnce) }
                    .buttonStyle(.bordered)

                Button("Always") { onDecision(.allowForSession) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(Color.orange.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
