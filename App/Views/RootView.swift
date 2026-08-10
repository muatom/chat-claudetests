import SwiftUI
import CoworkKit

struct RootView: View {
    @Environment(AppModel.self) private var app
    @State private var selectedTab = Tab.chats

    enum Tab: Hashable {
        case chats, files, settings
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            SessionListView()
                .tabItem { Label("Chats", systemImage: "bubble.left.and.bubble.right") }
                .tag(Tab.chats)

            FilesView()
                .tabItem { Label("Files", systemImage: "folder") }
                .tag(Tab.files)

            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        .overlay(alignment: .top) {
            if !app.hasAPIKey {
                MissingKeyBanner {
                    selectedTab = .settings
                }
            }
        }
    }
}

/// The app is useless without a key, so this is unmissable rather than tucked
/// into an error state the user only meets after their first message fails.
struct MissingKeyBanner: View {
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: "key.fill")
                Text("Add your Anthropic API key to get started")
                    .font(.footnote.weight(.medium))
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.accentColor.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 12)
        }
        .buttonStyle(.plain)
    }
}
