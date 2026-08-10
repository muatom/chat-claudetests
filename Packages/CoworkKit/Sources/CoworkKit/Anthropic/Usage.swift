import Foundation

/// Token counts for a single API response, and the running total for a session.
public struct Usage: Codable, Sendable, Hashable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheCreationInputTokens: Int
    public var cacheReadInputTokens: Int

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheCreationInputTokens: Int = 0,
        cacheReadInputTokens: Int = 0
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.cacheReadInputTokens = cacheReadInputTokens
    }

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cacheCreationInputTokens = "cache_creation_input_tokens"
        case cacheReadInputTokens = "cache_read_input_tokens"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Every field is optional on the wire: `message_start` carries the input
        // side, `message_delta` carries the final output count.
        inputTokens = try container.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        outputTokens = try container.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
        cacheCreationInputTokens = try container.decodeIfPresent(Int.self, forKey: .cacheCreationInputTokens) ?? 0
        cacheReadInputTokens = try container.decodeIfPresent(Int.self, forKey: .cacheReadInputTokens) ?? 0
    }

    /// Combines the two usage frames of one streamed response.
    ///
    /// `message_start` reports input/cache tokens with a placeholder output
    /// count; `message_delta` reports the final output count. Taking the max of
    /// each field gets the right answer regardless of which frame carried what,
    /// and is safe to apply repeatedly.
    public func merging(_ other: Usage) -> Usage {
        Usage(
            inputTokens: Swift.max(inputTokens, other.inputTokens),
            outputTokens: Swift.max(outputTokens, other.outputTokens),
            cacheCreationInputTokens: Swift.max(cacheCreationInputTokens, other.cacheCreationInputTokens),
            cacheReadInputTokens: Swift.max(cacheReadInputTokens, other.cacheReadInputTokens)
        )
    }

    /// Sums usage across the many API round-trips that make up one agent run.
    public static func + (lhs: Usage, rhs: Usage) -> Usage {
        Usage(
            inputTokens: lhs.inputTokens + rhs.inputTokens,
            outputTokens: lhs.outputTokens + rhs.outputTokens,
            cacheCreationInputTokens: lhs.cacheCreationInputTokens + rhs.cacheCreationInputTokens,
            cacheReadInputTokens: lhs.cacheReadInputTokens + rhs.cacheReadInputTokens
        )
    }

    public static func += (lhs: inout Usage, rhs: Usage) {
        lhs = lhs + rhs
    }

    /// Total tokens the model actually read, however they were billed.
    public var totalPromptTokens: Int {
        inputTokens + cacheCreationInputTokens + cacheReadInputTokens
    }

    public var isEmpty: Bool {
        inputTokens == 0 && outputTokens == 0
            && cacheCreationInputTokens == 0 && cacheReadInputTokens == 0
    }

    /// Estimated USD cost at the model's list rates.
    public func estimatedCost(for model: AnthropicModel) -> Decimal {
        let million = Decimal(1_000_000)
        let input = Decimal(inputTokens) * model.inputPricePerMTok / million
        let output = Decimal(outputTokens) * model.outputPricePerMTok / million
        let cacheWrite = Decimal(cacheCreationInputTokens) * model.cacheWritePricePerMTok / million
        let cacheRead = Decimal(cacheReadInputTokens) * model.cacheReadPricePerMTok / million
        return input + output + cacheWrite + cacheRead
    }
}
