import Foundation

/// Everything that can go wrong between us and `api.anthropic.com`.
public enum AnthropicError: Error, Sendable, Equatable {
    /// No API key in the Keychain yet.
    case missingAPIKey
    /// A request was built that the API would reject outright.
    case invalidConfiguration(String)
    /// Non-2xx HTTP response, with the API's own error envelope parsed out.
    case api(status: Int, type: String, message: String, requestID: String?)
    /// An `event: error` frame arrived mid-stream.
    case streamError(type: String, message: String)
    /// URLSession-level failure (offline, DNS, TLS, timeout).
    case transport(message: String, isRetryable: Bool)
    /// The response body was not the shape we expected.
    case decoding(String)

    /// Whether retrying the identical request could plausibly succeed.
    ///
    /// 429 and 5xx/529 are retryable; 4xx client errors are not — retrying a
    /// malformed request just burns time and rate limit.
    public var isRetryable: Bool {
        switch self {
        case .api(let status, _, _, _):
            return status == 429 || status == 408 || status == 409 || status >= 500
        case .transport(_, let isRetryable):
            return isRetryable
        case .missingAPIKey, .invalidConfiguration, .streamError, .decoding:
            return false
        }
    }

    /// True when the fix is "go to Settings and paste a working key".
    public var isAuthProblem: Bool {
        switch self {
        case .missingAPIKey:
            return true
        case .api(let status, _, _, _):
            return status == 401 || status == 403
        default:
            return false
        }
    }
}

extension AnthropicError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "No API key set. Add your Anthropic API key in Settings."
        case .invalidConfiguration(let detail):
            return "Invalid request configuration: \(detail)"
        case .api(let status, let type, let message, _):
            switch status {
            case 401, 403:
                return "The API rejected your key (\(status) \(type)). Check it in Settings."
            case 429:
                return "Rate limited. \(message)"
            case 413:
                return "The conversation is too large to send. Start a new session or let compaction run."
            case 529:
                return "Anthropic's API is overloaded. Try again in a moment."
            default:
                return "API error \(status) (\(type)): \(message)"
            }
        case .streamError(let type, let message):
            return "Stream error (\(type)): \(message)"
        case .transport(let message, _):
            return "Network error: \(message)"
        case .decoding(let detail):
            return "Unexpected response from the API: \(detail)"
        }
    }
}

extension AnthropicError {
    /// Parses `{"type":"error","error":{"type":…,"message":…}}` out of a body.
    /// Falls back to the raw text when the body is not the documented shape,
    /// so a proxy's HTML error page still produces something readable.
    static func fromResponseBody(_ data: Data, status: Int, requestID: String?) -> AnthropicError {
        if let json = try? JSONValue.decode(from: data),
           let error = json["error"],
           let message = error["message"]?.stringValue {
            let type = error["type"]?.stringValue ?? "api_error"
            return .api(status: status, type: type, message: message, requestID: requestID)
        }
        let raw = String(decoding: data, as: UTF8.self)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return .api(
            status: status,
            type: "api_error",
            message: trimmed.isEmpty ? "(empty response body)" : String(trimmed.prefix(500)),
            requestID: requestID
        )
    }
}
