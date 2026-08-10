import SwiftUI
import CoworkKit

enum ChatDestination: Hashable {
    case new
    case existing(UUID)
}

struct SessionListView: View {
    @Environment(AppModel.self) private var app
    @State private var path: [ChatDestination] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if app.summaries.isEmpty {
                    ContentUnavailableView {
                        Label("No conversations", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("Start one and the agent will work on the files in your workspace.")
                    } actions: {
                        Button("New chat") { path.append(.new) }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    List {
                        ForEach(app.summaries) { summary in
                            NavigationLink(value: ChatDestination.existing(summary.id)) {
                                SessionRow(summary: summary)
                            }
                        }
                        .onDelete(perform: delete)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Cowork")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        path.append(.new)
                    } label: {
                        Label("New chat", systemImage: "square.and.pencil")
                    }
                }
            }
            .navigationDestination(for: ChatDestination.self) { destination in
                switch destination {
                case .new:
                    ChatScreen(sessionID: nil)
                case .existing(let id):
                    ChatScreen(sessionID: id)
                }
            }
        }
        .onAppear { app.refreshSummaries() }
    }

    private func delete(at offsets: IndexSet) {
        for index in offsets {
            app.delete(app.summaries[index].id)
        }
    }
}

struct SessionRow: View {
    let summary: SessionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(summary.title)
                .font(.body.weight(.medium))
                .lineLimit(1)
            if !summary.preview.isEmpty {
                Text(summary.preview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                Text(summary.updatedAt, format: .relative(presentation: .named))
                Text("·")
                Text(AnthropicModel.model(withID: summary.modelID).displayName)
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}

/// Owns a `ChatViewModel` for the lifetime of one pushed conversation.
///
/// Built in `.task` rather than in `init` so pushing the screen doesn't hit the
/// disk during a navigation transition.
struct ChatScreen: View {
    let sessionID: UUID?

    @Environment(AppModel.self) private var app
    @State private var viewModel: ChatViewModel?

    var body: some View {
        Group {
            if let viewModel {
                ChatView(viewModel: viewModel)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            guard viewModel == nil else { return }
            let session = sessionID.flatMap { app.loadSession($0) } ?? app.newSession()
            viewModel = ChatViewModel(session: session, app: app)
        }
    }
}
