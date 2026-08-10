import Foundation
import Observation

/// Everything the user can tune, persisted to `UserDefaults`.
///
/// Decoding is field-by-field with defaults so adding a setting never orphans an
/// existing install's preferences.
public struct AppSettings: Codable, Sendable, Equatable {
    public var modelID: String
    public var effort: Effort
    public var thinkingEnabled: Bool
    /// Show a readable summary of the model's reasoning while it streams.
    public var showThinkingSummary: Bool
    public var maxTokens: Int
    public var enableCompaction: Bool
    public var enableFallbacks: Bool
    /// Server-side web search and fetch.
    public var enableWebTools: Bool
    public var maxAgentIterations: Int
    public var javascriptTimeoutSeconds: Double
    public var permissions: [String: PermissionPolicy]
    /// Appended to the system prompt. Kept stable between requests so it does
    /// not thrash the prompt cache.
    public var customInstructions: String

    public init(
        modelID: String = AnthropicModel.opus5.id,
        effort: Effort = .high,
        thinkingEnabled: Bool = true,
        showThinkingSummary: Bool = true,
        maxTokens: Int = 32_000,
        enableCompaction: Bool = true,
        enableFallbacks: Bool = true,
        enableWebTools: Bool = true,
        maxAgentIterations: Int = 40,
        javascriptTimeoutSeconds: Double = 10,
        permissions: [String: PermissionPolicy] = [:],
        customInstructions: String = ""
    ) {
        self.modelID = modelID
        self.effort = effort
        self.thinkingEnabled = thinkingEnabled
        self.showThinkingSummary = showThinkingSummary
        self.maxTokens = maxTokens
        self.enableCompaction = enableCompaction
        self.enableFallbacks = enableFallbacks
        self.enableWebTools = enableWebTools
        self.maxAgentIterations = maxAgentIterations
        self.javascriptTimeoutSeconds = javascriptTimeoutSeconds
        self.permissions = permissions
        self.customInstructions = customInstructions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = AppSettings()
        modelID = try container.decodeIfPresent(String.self, forKey: .modelID) ?? fallback.modelID
        effort = try container.decodeIfPresent(Effort.self, forKey: .effort) ?? fallback.effort
        thinkingEnabled = try container.decodeIfPresent(Bool.self, forKey: .thinkingEnabled) ?? fallback.thinkingEnabled
        showThinkingSummary = try container.decodeIfPresent(Bool.self, forKey: .showThinkingSummary) ?? fallback.showThinkingSummary
        maxTokens = try container.decodeIfPresent(Int.self, forKey: .maxTokens) ?? fallback.maxTokens
        enableCompaction = try container.decodeIfPresent(Bool.self, forKey: .enableCompaction) ?? fallback.enableCompaction
        enableFallbacks = try container.decodeIfPresent(Bool.self, forKey: .enableFallbacks) ?? fallback.enableFallbacks
        enableWebTools = try container.decodeIfPresent(Bool.self, forKey: .enableWebTools) ?? fallback.enableWebTools
        maxAgentIterations = try container.decodeIfPresent(Int.self, forKey: .maxAgentIterations) ?? fallback.maxAgentIterations
        javascriptTimeoutSeconds = try container.decodeIfPresent(Double.self, forKey: .javascriptTimeoutSeconds) ?? fallback.javascriptTimeoutSeconds
        permissions = try container.decodeIfPresent([String: PermissionPolicy].self, forKey: .permissions) ?? fallback.permissions
        customInstructions = try container.decodeIfPresent(String.self, forKey: .customInstructions) ?? fallback.customInstructions
    }

    public var model: AnthropicModel { AnthropicModel.model(withID: modelID) }

    public var thinking: ThinkingConfig {
        thinkingEnabled ? .adaptive(summarized: showThinkingSummary) : .disabled
    }

    /// Resolves settings that contradict each other or the API's rules.
    ///
    /// The UI hides the invalid combinations, but this is the backstop that
    /// keeps a restored-from-disk settings blob from producing a 400.
    public func normalized() -> AppSettings {
        var copy = self
        if !copy.thinkingEnabled, !copy.effort.allowsDisabledThinking {
            copy.effort = .high
        }
        copy.maxTokens = min(max(copy.maxTokens, 1024), copy.model.maxOutputTokens)
        copy.maxAgentIterations = min(max(copy.maxAgentIterations, 1), 200)
        copy.javascriptTimeoutSeconds = min(max(copy.javascriptTimeoutSeconds, 1), 60)
        return copy
    }

    public func policy(forTool name: String, defaultPolicy: PermissionPolicy) -> PermissionPolicy {
        permissions[name] ?? defaultPolicy
    }
}

/// Observable wrapper so SwiftUI views update when a setting changes, and every
/// change is written straight through to `UserDefaults`.
///
/// `settings` is a hand-written tracked computed property rather than a stored
/// one with `didSet`. The `@Observable` macro turns stored properties into
/// computed ones, and a computed property cannot carry a property observer — so
/// the write-through has to live in an explicit setter that calls `access` and
/// `withMutation` itself. This is the documented pattern for computed properties
/// in an observable class, and it keeps SwiftUI bindings working.
@Observable
public final class SettingsStore {
    private static let key = "cowork.settings"

    @ObservationIgnored private var storage: AppSettings
    @ObservationIgnored private let defaults: UserDefaults

    public var settings: AppSettings {
        get {
            access(keyPath: \.settings)
            return storage
        }
        set {
            withMutation(keyPath: \.settings) {
                storage = newValue
            }
            persist()
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            self.storage = decoded.normalized()
        } else {
            self.storage = AppSettings()
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(storage) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
