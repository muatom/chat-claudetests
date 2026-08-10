import Foundation
import Observation
import SwiftUI
import UserNotifications
import CoworkKit

/// Wires the app's long-lived pieces together and owns the session list.
@MainActor
@Observable
final class AppModel {
    let settings = SettingsStore()
    let workspace = WorkspaceManager()
    let apiKeyStore = APIKeyStore()
    let registry = ToolRegistry()

    private(set) var sessionStore: SessionStore?
    private(set) var summaries: [SessionSummary] = []
    private(set) var startupError: String?

    /// Mirrors the Keychain so views can react without hitting it on every draw.
    var hasAPIKey: Bool = false

    init() {
        do {
            sessionStore = try SessionStore()
        } catch {
            startupError = "Could not open the session store: \(error.localizedDescription)"
        }
        hasAPIKey = apiKeyStore.hasKey
        seedBundledSkills()
        refreshSummaries()
    }

    // MARK: - Sessions

    func refreshSummaries() {
        summaries = sessionStore?.summaries() ?? []
    }

    func newSession() -> ChatSession {
        ChatSession(
            modelID: settings.settings.modelID,
            workspaceRootID: workspace.activeRootID
        )
    }

    func loadSession(_ id: UUID) -> ChatSession? {
        try? sessionStore?.load(id)
    }

    func save(_ session: ChatSession) {
        guard !session.isEmpty else { return }
        try? sessionStore?.save(session)
        refreshSummaries()
    }

    func delete(_ id: UUID) {
        try? sessionStore?.delete(id)
        refreshSummaries()
    }

    // MARK: - API access

    /// The key is read from the Keychain per request rather than cached in
    /// memory, so revoking it in Settings takes effect on the very next call.
    func makeClient() -> AnthropicClient {
        let store = apiKeyStore
        return AnthropicClient(apiKeyProvider: {
            guard let key = try store.load(), !key.isEmpty else {
                throw AnthropicError.missingAPIKey
            }
            return key
        })
    }

    func setAPIKey(_ key: String) {
        try? apiKeyStore.save(key)
        hasAPIKey = apiKeyStore.hasKey
    }

    func clearAPIKey() {
        try? apiKeyStore.clear()
        hasAPIKey = false
    }

    // MARK: - Workspace

    var workspaceDisplayName: String {
        workspace.activeRoot?.displayName ?? "Workspace"
    }

    /// Synchronous scoped access for UI reads (the file browser).
    ///
    /// Agent runs use `beginAccess()` directly and hold the scope for the whole
    /// run; browsing is fine with short-lived scopes.
    func withWorkspace<T>(_ body: (WorkspacePath) throws -> T) -> T? {
        guard let access = try? workspace.beginAccess() else { return nil }
        defer { access.end() }
        return try? body(access.path)
    }

    /// Copies the starter skills out of the app bundle on first launch. Existing
    /// skills are never overwritten, so a user's edits survive app updates.
    private func seedBundledSkills() {
        guard let bundled = Bundle.main.url(forResource: "Skills", withExtension: nil),
              let workspaceURL = try? workspace.builtInWorkspaceURL()
        else { return }
        SkillLoader.seedBundledSkills(
            from: bundled,
            into: WorkspacePath(root: workspaceURL)
        )
    }

    // MARK: - Notifications

    func requestNotificationPermissionIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    /// Tells the user a run finished while they were elsewhere. iOS gives an
    /// agent no real background execution, so this fires for runs that complete
    /// inside the short grace period after backgrounding — it is a courtesy, not
    /// a guarantee.
    func notifyRunFinished(title: String, body: String) async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        try? await center.add(request)
    }
}
