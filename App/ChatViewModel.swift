import Foundation
import Observation
import SwiftUI
import UIKit
import CoworkKit

/// A tool call currently in flight, shown as a live row at the end of the transcript.
struct ActiveToolCall: Identifiable, Equatable {
    let id: String
    let name: String
    let summary: String
}

/// An approval waiting on the user.
///
/// A class rather than a struct so the resume-once guard is shared: the card can
/// be tapped, the run cancelled, and the view rebuilt without ever resuming the
/// same continuation twice — which would trap.
@MainActor
final class PendingPermission: Identifiable {
    let request: PermissionRequest
    private var resolver: ((PermissionDecision) -> Void)?

    var id: UUID { request.id }

    init(request: PermissionRequest, resolver: @escaping (PermissionDecision) -> Void) {
        self.request = request
        self.resolver = resolver
    }

    func resolve(_ decision: PermissionDecision) {
        guard let resolver else { return }
        self.resolver = nil
        resolver(decision)
    }
}

@MainActor
@Observable
final class ChatViewModel {
    private(set) var session: ChatSession
    private(set) var transcript: [TranscriptItem] = []

    var composerText = ""
    private(set) var isRunning = false
    /// Text streaming in before it lands in a persisted message.
    private(set) var streamingText = ""
    private(set) var streamingThinking = ""
    private(set) var activeTools: [ActiveToolCall] = []
    var pendingPermission: PendingPermission?

    private let app: AppModel
    private var runTask: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    init(session: ChatSession, app: AppModel) {
        self.session = session
        self.app = app
        rebuildTranscript()
    }

    var model: AnthropicModel { app.settings.settings.model }

    var estimatedCost: Decimal { session.usage.estimatedCost(for: model) }

    var contextFraction: Double {
        guard model.contextWindow > 0 else { return 0 }
        return min(1, Double(session.usage.totalPromptTokens) / Double(model.contextWindow))
    }

    var canSend: Bool {
        !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isRunning
    }

    // MARK: - Sending

    func send() {
        let text = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }

        composerText = ""
        append(WireMessage.user(text: text))

        isRunning = true
        beginBackgroundTask()

        // Unstructured tasks inherit the enclosing actor, so this stays on the
        // main actor throughout — no hopping needed to touch view state.
        runTask = Task { [weak self] in
            await self?.runAgent()
            self?.finishRun()
        }
    }

    func stop() {
        // Resolve any open approval first, or the run would sit blocked on a
        // continuation that nothing will ever answer.
        pendingPermission?.resolve(.deny(reason: "The user stopped the run."))
        pendingPermission = nil
        runTask?.cancel()
    }

    func resolvePermission(_ decision: PermissionDecision) {
        pendingPermission?.resolve(decision)
        pendingPermission = nil
    }

    private func runAgent() async {
        let settings = app.settings.settings

        let access: WorkspaceAccess
        do {
            access = try app.workspace.beginAccess()
        } catch {
            appendNotice(.error, AgentRunner.describe(error))
            return
        }
        defer { access.end() }

        let context = ToolContext(
            workspace: access.path,
            skills: SkillLoader.load(from: access.path),
            javascriptTimeout: settings.javascriptTimeoutSeconds
        )

        let engine = PermissionEngine(policies: settings.permissions) { [weak self] request in
            await withCheckedContinuation { (continuation: CheckedContinuation<PermissionDecision, Never>) in
                Task { @MainActor in
                    guard let self else {
                        continuation.resume(returning: .deny(reason: nil))
                        return
                    }
                    self.pendingPermission = PendingPermission(request: request) { decision in
                        continuation.resume(returning: decision)
                    }
                }
            }
        }

        let runner = AgentRunner(
            client: app.makeClient(),
            registry: app.registry,
            permissions: engine
        )

        for await event in runner.run(
            messages: session.messages,
            context: context,
            settings: settings,
            workspaceName: app.workspaceDisplayName
        ) {
            handle(event)
        }
    }

    private func handle(_ event: AgentEvent) {
        switch event {
        case .runStarted:
            break

        case .textDelta(let text):
            streamingText += text

        case .thinkingDelta(let text):
            streamingThinking += text

        case .toolStarted(let id, let name, let input):
            let summary = app.registry.tool(named: name)?.approvalSummary(for: input) ?? name
            activeTools.append(ActiveToolCall(id: id, name: name, summary: summary))

        case .toolFinished(let id, _, _):
            activeTools.removeAll { $0.id == id }

        case .messageAppended(let message):
            // The streamed text now lives in a real message; clearing the live
            // buffers here is what stops it rendering twice.
            streamingText = ""
            streamingThinking = ""
            append(message)

        case .usageAdded(let usage):
            session.usage += usage

        case .notice(let kind, let text):
            appendNotice(kind, text)

        case .runFinished(let reason):
            handleFinish(reason)
        }
    }

    private func handleFinish(_ reason: AgentFinishReason) {
        switch reason {
        case .cancelled:
            appendNotice(.cancelled, "Stopped.")
        case .completed, .iterationLimit, .refused, .failed:
            // These already produced their own notice inside the runner.
            break
        }

        if UIApplication.shared.applicationState != .active {
            let title = session.title
            let preview = session.preview()
            Task { [app] in
                await app.notifyRunFinished(
                    title: title,
                    body: preview.isEmpty ? "Your agent run finished." : preview
                )
            }
        }
    }

    private func finishRun() {
        isRunning = false
        streamingText = ""
        streamingThinking = ""
        activeTools = []
        pendingPermission?.resolve(.deny(reason: "The run ended."))
        pendingPermission = nil
        endBackgroundTask()
        save()
    }

    // MARK: - Session mutation

    private func append(_ message: WireMessage) {
        session.messages.append(message)
        if session.title == "New session" {
            session.title = session.derivedTitle()
        }
        rebuildTranscript()
        save()
    }

    private func appendNotice(_ kind: SessionNotice.Kind, _ text: String) {
        session.notices.append(SessionNotice(
            kind: kind,
            text: text,
            afterMessageIndex: max(0, session.messages.count - 1)
        ))
        rebuildTranscript()
        save()
    }

    private func rebuildTranscript() {
        transcript = TranscriptBuilder.build(from: session)
    }

    private func save() {
        app.save(session)
    }

    // MARK: - Background grace period

    /// iOS gives a backgrounded app a short window to finish what it started.
    /// This claims it so a run that is nearly done isn't killed the moment the
    /// user switches apps. It is not — and cannot be — true background execution.
    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "cowork.agent-run") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
