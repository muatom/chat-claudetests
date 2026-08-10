import Foundation

/// A Claude model the app can talk to, with the numbers needed to show cost.
///
/// Prices are Anthropic first-party list rates in USD per million tokens.
/// Cache pricing is derived rather than hardcoded: a 5-minute cache write costs
/// 1.25x the input rate, and a cache read costs 0.1x.
public struct AnthropicModel: Sendable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let blurb: String
    public let contextWindow: Int
    public let maxOutputTokens: Int
    public let inputPricePerMTok: Decimal
    public let outputPricePerMTok: Decimal

    public var cacheWritePricePerMTok: Decimal { inputPricePerMTok * Decimal(string: "1.25")! }
    public var cacheReadPricePerMTok: Decimal { inputPricePerMTok * Decimal(string: "0.1")! }

    public init(
        id: String,
        displayName: String,
        blurb: String,
        contextWindow: Int,
        maxOutputTokens: Int,
        inputPricePerMTok: Decimal,
        outputPricePerMTok: Decimal
    ) {
        self.id = id
        self.displayName = displayName
        self.blurb = blurb
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
        self.inputPricePerMTok = inputPricePerMTok
        self.outputPricePerMTok = outputPricePerMTok
    }
}

extension AnthropicModel {
    public static let opus5 = AnthropicModel(
        id: "claude-opus-5",
        displayName: "Claude Opus 5",
        blurb: "Best for hard, multi-step work. Default.",
        contextWindow: 1_000_000,
        maxOutputTokens: 128_000,
        inputPricePerMTok: 5,
        outputPricePerMTok: 25
    )

    public static let sonnet5 = AnthropicModel(
        id: "claude-sonnet-5",
        displayName: "Claude Sonnet 5",
        blurb: "Near-Opus quality, noticeably cheaper.",
        contextWindow: 1_000_000,
        maxOutputTokens: 128_000,
        inputPricePerMTok: 3,
        outputPricePerMTok: 15
    )

    public static let haiku45 = AnthropicModel(
        id: "claude-haiku-4-5",
        displayName: "Claude Haiku 4.5",
        blurb: "Fastest and cheapest. Good for simple edits.",
        contextWindow: 200_000,
        maxOutputTokens: 64_000,
        inputPricePerMTok: 1,
        outputPricePerMTok: 5
    )

    public static let all: [AnthropicModel] = [.opus5, .sonnet5, .haiku45]

    public static func model(withID id: String) -> AnthropicModel {
        all.first { $0.id == id } ?? .opus5
    }
}

/// How much thinking and overall token spend the model should invest.
///
/// Sent as `output_config.effort`. Not a top-level parameter.
public enum Effort: String, Sendable, CaseIterable, Codable, Identifiable {
    case low
    case medium
    case high
    case xhigh
    case max

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra high"
        case .max: return "Max"
        }
    }

    public var blurb: String {
        switch self {
        case .low: return "Quick, scoped answers. Cheapest."
        case .medium: return "Good balance for routine work."
        case .high: return "The default. Solid for most tasks."
        case .xhigh: return "Best for heavy coding and agent runs."
        case .max: return "Deepest reasoning. Slow and expensive."
        }
    }

    /// Turning thinking off is only legal at `high` or below — pairing
    /// `thinking: {"type": "disabled"}` with `xhigh` or `max` is a 400.
    public var allowsDisabledThinking: Bool {
        switch self {
        case .low, .medium, .high: return true
        case .xhigh, .max: return false
        }
    }
}

/// Whether the model thinks, and whether we get to see a summary of it.
public enum ThinkingConfig: Sendable, Hashable, Codable {
    /// Claude decides how much to think per request. This is the default
    /// behaviour on Opus 5 even when the parameter is omitted entirely.
    ///
    /// `summarized` matters for a streaming UI: the API default is `omitted`,
    /// which streams thinking blocks with empty text and looks to the user like
    /// a long dead pause before any output appears.
    case adaptive(summarized: Bool)
    /// Explicitly off. Only valid at effort `high` or below.
    case disabled

    public var isEnabled: Bool {
        if case .adaptive = self { return true }
        return false
    }

    public var showsSummary: Bool {
        if case .adaptive(let summarized) = self { return summarized }
        return false
    }

    public var json: JSONValue {
        switch self {
        case .adaptive(let summarized):
            return ["type": "adaptive", "display": .string(summarized ? "summarized" : "omitted")]
        case .disabled:
            return ["type": "disabled"]
        }
    }
}
