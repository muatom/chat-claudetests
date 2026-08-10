import SwiftUI
import CoworkKit

struct ChatView: View {
    @Bindable var viewModel: ChatViewModel
    @Environment(AppModel.self) private var app

    @FocusState private var composerFocused: Bool
    private let bottomAnchor = "transcript-bottom"

    var body: some View {
        VStack(spacing: 0) {
            transcript
            Divider()
            composer
        }
        .navigationTitle(viewModel.session.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if viewModel.isRunning {
                    Button(role: .destructive) {
                        viewModel.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.circle.fill")
                    }
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !viewModel.session.usage.isEmpty {
                UsageBar(
                    usage: viewModel.session.usage,
                    model: viewModel.model,
                    contextFraction: viewModel.contextFraction
                )
            }
        }
        .task {
            await app.requestNotificationPermissionIfNeeded()
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if viewModel.transcript.isEmpty && !viewModel.isRunning {
                        EmptyConversationView(workspaceName: app.workspaceDisplayName)
                            .padding(.top, 60)
                    }

                    ForEach(viewModel.transcript) { item in
                        row(for: item)
                    }

                    if !viewModel.streamingThinking.isEmpty && viewModel.streamingText.isEmpty {
                        ThinkingRow(text: viewModel.streamingThinking)
                    }

                    if !viewModel.streamingText.isEmpty {
                        AssistantMessageRow(text: viewModel.streamingText)
                    }

                    ForEach(viewModel.activeTools) { tool in
                        RunningToolRow(tool: tool)
                    }

                    if let pending = viewModel.pendingPermission {
                        ApprovalCard(request: pending.request) { decision in
                            viewModel.resolvePermission(decision)
                        }
                    }

                    if viewModel.isRunning
                        && viewModel.streamingText.isEmpty
                        && viewModel.streamingThinking.isEmpty
                        && viewModel.activeTools.isEmpty
                        && viewModel.pendingPermission == nil {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Working…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Color.clear
                        .frame(height: 1)
                        .id(bottomAnchor)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: viewModel.transcript.count) { scrollToBottom(proxy) }
            .onChange(of: viewModel.streamingText) { scrollToBottom(proxy) }
            .onChange(of: viewModel.activeTools.count) { scrollToBottom(proxy) }
            .onChange(of: viewModel.pendingPermission?.id) { scrollToBottom(proxy) }
        }
    }

    @ViewBuilder
    private func row(for item: TranscriptItem) -> some View {
        switch item {
        case .userText(_, let text):
            UserMessageRow(text: text)
        case .assistantText(_, let text):
            AssistantMessageRow(text: text)
        case .thinking(_, let text):
            ThinkingRow(text: text)
        case .toolCall(_, _, let name, let input, let result):
            ToolCallRow(name: name, input: input, result: result)
        case .webSearch(_, let query):
            WebActivityRow(icon: "magnifyingglass", label: "Searched", detail: query)
        case .webFetch(_, let url):
            WebActivityRow(icon: "arrow.down.doc", label: "Fetched", detail: url)
        case .webResults(_, let links):
            WebResultsRow(links: links)
        case .notice(let notice):
            NoticeRow(notice: notice)
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Message", text: $viewModel.composerText, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .focused($composerFocused)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .disabled(viewModel.isRunning)

            Button {
                composerFocused = false
                viewModel.send()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.hierarchical)
            }
            .disabled(!viewModel.canSend)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.18)) {
            proxy.scrollTo(bottomAnchor, anchor: .bottom)
        }
    }
}

// MARK: - Supporting views

struct RunningToolRow: View {
    let tool: ActiveToolCall

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.mini)
            Image(systemName: ToolCallRow.icon(for: tool.name))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(tool.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct UsageBar: View {
    let usage: Usage
    let model: AnthropicModel
    let contextFraction: Double

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                Label(
                    "\(usage.totalPromptTokens.formatted()) in · \(usage.outputTokens.formatted()) out",
                    systemImage: "number"
                )
                if usage.cacheReadInputTokens > 0 {
                    Label("\(usage.cacheReadInputTokens.formatted()) cached", systemImage: "bolt.fill")
                        .foregroundStyle(.green)
                }
                Spacer(minLength: 0)
                Text(Self.currency.string(from: usage.estimatedCost(for: model) as NSDecimalNumber) ?? "")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            ProgressView(value: contextFraction)
                .tint(contextFraction > 0.85 ? .orange : .accentColor)
                .scaleEffect(y: 0.5, anchor: .center)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private static let currency: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        // Agent runs are often fractions of a cent; rounding to 2 places would
        // show every early session as "$0.00".
        formatter.maximumFractionDigits = 4
        return formatter
    }()
}

struct EmptyConversationView: View {
    let workspaceName: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text("Working in \(workspaceName)")
                .font(.headline)
            Text("Ask for something that touches your files — read them, write them, search them, or compute over them.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
    }
}
