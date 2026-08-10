import SwiftUI

/// A block-level Markdown renderer.
///
/// SwiftUI's `AttributedString(markdown:)` handles *inline* markup well —
/// emphasis, code spans, links — but flattens block structure: headings,
/// fenced code and lists all come out as one run of text. This walks the block
/// level itself and hands each paragraph's inline markup back to Foundation.
///
/// Written by hand rather than pulled from a package deliberately: the whole app
/// has zero third-party dependencies, which matters here because none of this
/// code can be compiled before it reaches a Mac. One less moving part.
enum MarkdownBlock: Identifiable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case code(id: Int, language: String, code: String)
    case list(id: Int, items: [String], ordered: Bool)
    case quote(id: Int, text: String)
    case rule(id: Int)

    var id: Int {
        switch self {
        case .heading(let id, _, _), .paragraph(let id, _), .code(let id, _, _),
             .list(let id, _, _), .quote(let id, _), .rule(let id):
            return id
        }
    }
}

enum MarkdownParser {
    static func parse(_ source: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var counter = 0
        var paragraph: [String] = []

        func nextID() -> Int {
            counter += 1
            return counter
        }

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(id: nextID(), text: paragraph.joined(separator: "\n")))
            paragraph.removeAll()
        }

        let lines = source.components(separatedBy: "\n")
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code. An unclosed fence runs to the end of the input, which
            // is what makes a code block render sensibly while still streaming.
            if trimmed.hasPrefix("```") {
                flushParagraph()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count,
                      !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(.code(id: nextID(), language: language, code: code.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                blocks.append(.rule(id: nextID()))
                index += 1
                continue
            }

            if let level = headingLevel(trimmed) {
                flushParagraph()
                let text = String(trimmed.drop(while: { $0 == "#" }))
                    .trimmingCharacters(in: .whitespaces)
                blocks.append(.heading(id: nextID(), level: level, text: text))
                index += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quote: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    quote.append(String(candidate.dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(id: nextID(), text: quote.joined(separator: "\n")))
                continue
            }

            if isBullet(trimmed) || isOrdered(trimmed) {
                flushParagraph()
                let ordered = isOrdered(trimmed)
                var items: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if ordered, isOrdered(candidate) {
                        items.append(stripOrderedMarker(candidate))
                    } else if !ordered, isBullet(candidate) {
                        items.append(String(candidate.dropFirst(2)))
                    } else {
                        break
                    }
                    index += 1
                }
                blocks.append(.list(id: nextID(), items: items, ordered: ordered))
                continue
            }

            paragraph.append(line)
            index += 1
        }

        flushParagraph()
        return blocks
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard hashes >= 1, hashes <= 6, line.dropFirst(hashes).hasPrefix(" ") else { return nil }
        return hashes
    }

    private static func isBullet(_ line: String) -> Bool {
        line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ")
    }

    private static func isOrdered(_ line: String) -> Bool {
        guard let dot = line.firstIndex(of: ".") else { return false }
        let digits = line[line.startIndex..<dot]
        return !digits.isEmpty && digits.allSatisfy(\.isNumber) && line[dot...].hasPrefix(". ")
    }

    private static func stripOrderedMarker(_ line: String) -> String {
        guard let dot = line.firstIndex(of: ".") else { return line }
        return String(line[line.index(after: dot)...]).trimmingCharacters(in: .whitespaces)
    }
}

/// Inline markup only — emphasis, code spans, links.
struct InlineMarkdownText: View {
    let text: String

    var body: some View {
        Text(attributed)
            .textSelection(.enabled)
    }

    private var attributed: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

struct MarkdownView: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(MarkdownParser.parse(text)) { block in
                switch block {
                case .heading(_, let level, let text):
                    InlineMarkdownText(text: text)
                        .font(headingFont(level))
                        .padding(.top, level <= 2 ? 6 : 2)

                case .paragraph(_, let text):
                    InlineMarkdownText(text: text)
                        .font(.body)

                case .code(_, let language, let code):
                    CodeBlockView(language: language, code: code)

                case .list(_, let items, let ordered):
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(ordered ? "\(index + 1)." : "•")
                                    .font(.body.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                InlineMarkdownText(text: item)
                                    .font(.body)
                            }
                        }
                    }

                case .quote(_, let text):
                    HStack(alignment: .top, spacing: 10) {
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.4))
                            .frame(width: 3)
                        InlineMarkdownText(text: text)
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }

                case .rule:
                    Divider()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title2.weight(.bold)
        case 2: return .title3.weight(.semibold)
        case 3: return .headline
        default: return .subheadline.weight(.semibold)
        }
    }
}

struct CodeBlockView: View {
    let language: String
    let code: String

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            // Code must never force the page to scroll sideways, so it gets its
            // own horizontal scroll view.
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
            }
        }
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
