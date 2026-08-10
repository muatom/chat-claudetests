import SwiftUI
import CoworkKit

struct SettingsView: View {
    @Environment(AppModel.self) private var app

    @State private var keyInput = ""
    @State private var maskedKey: String?
    @State private var isShowingFolderPicker = false
    @State private var folderError: String?
    @State private var skills: [Skill] = []

    var body: some View {
        @Bindable var settingsStore = app.settings

        NavigationStack {
            Form {
                apiKeySection

                Section("Model") {
                    Picker("Model", selection: $settingsStore.settings.modelID) {
                        ForEach(AnthropicModel.all) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    Text(settingsStore.settings.model.blurb)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("Effort", selection: $settingsStore.settings.effort) {
                        ForEach(availableEfforts(for: settingsStore.settings)) { effort in
                            Text(effort.displayName).tag(effort)
                        }
                    }
                    Text(settingsStore.settings.effort.blurb)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Toggle("Thinking", isOn: $settingsStore.settings.thinkingEnabled)
                    if settingsStore.settings.thinkingEnabled {
                        Toggle("Show reasoning", isOn: $settingsStore.settings.showThinkingSummary)
                    }
                } header: {
                    Text("Reasoning")
                } footer: {
                    // The API rejects disabled thinking above `high`, so say why
                    // the effort list just got shorter rather than silently
                    // changing the user's selection out from under them.
                    Text(settingsStore.settings.thinkingEnabled
                        ? "Claude decides how much to think per request. Turning reasoning off hides the summary but still costs the same."
                        : "With thinking off, effort is limited to High or below — the API rejects the other combinations.")
                }

                Section {
                    Toggle("Web search and fetch", isOn: $settingsStore.settings.enableWebTools)
                    Toggle("Automatic compaction", isOn: $settingsStore.settings.enableCompaction)
                    Toggle("Retry refusals on a fallback model", isOn: $settingsStore.settings.enableFallbacks)
                } header: {
                    Text("Capabilities")
                } footer: {
                    Text("Compaction summarises old turns server-side so long sessions survive the context window.")
                }

                permissionsSection

                workspaceSection

                skillsSection

                Section("Custom instructions") {
                    TextEditor(text: $settingsStore.settings.customInstructions)
                        .frame(minHeight: 100)
                        .font(.callout)
                    Text("Added to every system prompt. Keep it stable — editing it invalidates the prompt cache.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                advancedSection

                Section("About") {
                    LabeledContent("Version", value: Self.versionString)
                    Link(destination: URL(string: "https://console.anthropic.com/settings/keys")!) {
                        Label("Get an API key", systemImage: "arrow.up.right.square")
                    }
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $isShowingFolderPicker) {
                FolderPicker(onPick: addFolder)
                    .ignoresSafeArea()
            }
            .alert("Couldn't add that folder", isPresented: .constant(folderError != nil)) {
                Button("OK") { folderError = nil }
            } message: {
                Text(folderError ?? "")
            }
            .onAppear {
                loadSkills()
                refreshMaskedKey()
            }
        }
    }

    // MARK: - Sections

    private var apiKeySection: some View {
        Section {
            // Read from the Keychain once per appearance and cached — reading it
            // inside `body` would hit the Keychain on every redraw.
            if let maskedKey {
                LabeledContent("Key", value: maskedKey)
                Button("Remove key", role: .destructive) {
                    app.clearAPIKey()
                    keyInput = ""
                    refreshMaskedKey()
                }
            } else {
                SecureField("sk-ant-…", text: $keyInput)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Save key") {
                    app.setAPIKey(keyInput)
                    keyInput = ""
                    refreshMaskedKey()
                }
                .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("Anthropic API key")
        } footer: {
            Text("Stored in the device Keychain, never in a session file, and sent only to api.anthropic.com.")
        }
    }

    private var permissionsSection: some View {
        Section {
            ForEach(toolPolicyRows) { row in
                Picker(row.id, selection: policyBinding(for: row)) {
                    ForEach(PermissionPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .pickerStyle(.menu)
            }
        } header: {
            Text("Tool permissions")
        } footer: {
            Text("Tools that only read default to Allow. Anything that changes files or runs code asks first.")
        }
    }

    private var workspaceSection: some View {
        Section {
            ForEach(app.workspace.roots) { root in
                Button {
                    app.workspace.setActiveRoot(root.id)
                } label: {
                    HStack {
                        Image(systemName: root.kind == .builtIn ? "iphone" : "folder.badge.plus")
                            .foregroundStyle(.secondary)
                        Text(root.displayName)
                            .foregroundStyle(.primary)
                        Spacer()
                        if root.id == app.workspace.activeRootID {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                .swipeActions {
                    if root.kind == .external {
                        Button("Remove", role: .destructive) {
                            app.workspace.removeRoot(root.id)
                        }
                    }
                }
            }

            Button {
                isShowingFolderPicker = true
            } label: {
                Label("Add a folder…", systemImage: "plus")
            }
        } header: {
            Text("Workspace")
        } footer: {
            Text("The agent can only see inside the selected folder. \"On My iPhone\" is visible in the Files app under Cowork.")
        }
    }

    private var skillsSection: some View {
        Section {
            if skills.isEmpty {
                Text("No skills in this workspace.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(skills) { skill in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(skill.name)
                            .font(.callout.weight(.medium))
                        Text(skill.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Skills")
        } footer: {
            Text("Folders in Skills/ containing a SKILL.md. Only names and descriptions go into the prompt; the agent loads the rest when it needs it.")
        }
    }

    private var advancedSection: some View {
        @Bindable var settingsStore = app.settings

        return Section {
            Stepper(
                "Max response tokens: \(settingsStore.settings.maxTokens.formatted())",
                value: $settingsStore.settings.maxTokens,
                in: 4096...settingsStore.settings.model.maxOutputTokens,
                step: 4096
            )
            Stepper(
                "Max steps per run: \(settingsStore.settings.maxAgentIterations)",
                value: $settingsStore.settings.maxAgentIterations,
                in: 5...200,
                step: 5
            )
            Stepper(
                "JavaScript timeout: \(Int(settingsStore.settings.javascriptTimeoutSeconds))s",
                value: $settingsStore.settings.javascriptTimeoutSeconds,
                in: 1...60,
                step: 1
            )
        } header: {
            Text("Limits")
        } footer: {
            Text("A JavaScript run that overruns its timeout is reported to the model and abandoned — iOS gives no way to kill a runaway script cleanly.")
        }
    }

    // MARK: - Helpers

    /// Hides the effort levels the API would reject for the current thinking
    /// setting, so an invalid pair can never be selected in the first place.
    private func availableEfforts(for settings: AppSettings) -> [Effort] {
        settings.thinkingEnabled
            ? Effort.allCases
            : Effort.allCases.filter(\.allowsDisabledThinking)
    }

    /// Flattened out of `[any Tool]` so `ForEach` gets a plain `Identifiable`
    /// value type instead of an existential.
    struct ToolPolicyRow: Identifiable {
        let id: String
        let defaultPolicy: PermissionPolicy
    }

    private var toolPolicyRows: [ToolPolicyRow] {
        app.registry.tools.map { ToolPolicyRow(id: $0.name, defaultPolicy: $0.defaultPolicy) }
    }

    private func policyBinding(for row: ToolPolicyRow) -> Binding<PermissionPolicy> {
        Binding(
            get: { app.settings.settings.permissions[row.id] ?? row.defaultPolicy },
            set: { app.settings.settings.permissions[row.id] = $0 }
        )
    }

    private func addFolder(_ url: URL) {
        // A bookmark can only be minted while the picker's grant is open.
        guard url.startAccessingSecurityScopedResource() else {
            folderError = "iOS denied access to that folder."
            return
        }
        defer { url.stopAccessingSecurityScopedResource() }

        do {
            try app.workspace.addExternalRoot(url: url)
            loadSkills()
        } catch {
            folderError = error.localizedDescription
        }
    }

    private func loadSkills() {
        skills = app.withWorkspace { SkillLoader.load(from: $0).skills } ?? []
    }

    private func refreshMaskedKey() {
        maskedKey = app.apiKeyStore.maskedDescription()
    }

    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }
}
