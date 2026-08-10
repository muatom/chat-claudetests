import Foundation

/// The one thing `AgentRunner` needs from the network layer.
///
/// Exists so the agent loop can be tested against scripted turns instead of the
/// live API — the loop's tricky parts (result pairing, ordering, `pause_turn`
/// resumption, iteration caps) are exactly the parts you cannot exercise
/// reliably against a real model.
public protocol MessagesStreaming: Sendable {
    func stream(_ spec: MessagesRequestSpec) -> AsyncThrowingStream<StreamEvent, Error>
}

/// Talks to `api.anthropic.com` over raw HTTP.
///
/// There is no official Anthropic SDK for Swift, so this is a hand-rolled client
/// against `POST /v1/messages`. It streams, retries transient failures, and hands
/// back semantic `StreamEvent`s assembled by `MessageStreamDecoder`.
public struct AnthropicClient: MessagesStreaming, @unchecked Sendable {
    public typealias APIKeyProvider = @Sendable () async throws -> String

    /// Retries apply only before the first event reaches the caller — see
    /// `performStream`.
    public static let maxRetries = 3

    private let apiKeyProvider: APIKeyProvider
    private let session: URLSession
    private let baseURL: URL

    public init(
        apiKeyProvider: @escaping APIKeyProvider,
        session: URLSession = AnthropicClient.makeSession(),
        baseURL: URL = URL(string: "https://api.anthropic.com")!
    ) {
        self.apiKeyProvider = apiKeyProvider
        self.session = session
        self.baseURL = baseURL
    }

    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        // This is the idle gap *between* packets, not the total call duration.
        // The API sends keep-alive pings during long thinking turns, so a
        // generous value here costs nothing and survives slow reasoning.
        configuration.timeoutIntervalForRequest = 180
        // A single agentic turn can legitimately run for many minutes.
        configuration.timeoutIntervalForResource = 3600
        configuration.waitsForConnectivity = true
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    // MARK: - Streaming

    /// Streams one assistant turn.
    ///
    /// The final element is always `.completed`, carrying the assembled message
    /// ready to append to the conversation.
    public func stream(_ spec: MessagesRequestSpec) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await runWithRetries(spec, continuation: continuation)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private func runWithRetries(
        _ spec: MessagesRequestSpec,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    ) async throws {
        let validated = try spec.validated()
        var attempt = 0

        while true {
            do {
                try await performStream(validated, continuation: continuation)
                return
            } catch let failure as AttemptFailure {
                // Once any event has reached the caller we are committed: a retry
                // would replay text the user has already seen. Surface instead.
                guard !failure.didEmit,
                      failure.underlying.isRetryable,
                      attempt < Self.maxRetries
                else {
                    throw failure.underlying
                }
                attempt += 1
                try await Task.sleep(
                    nanoseconds: Self.backoffNanoseconds(attempt: attempt, retryAfter: failure.retryAfter)
                )
            }
        }
    }

    private func performStream(
        _ spec: MessagesRequestSpec,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    ) async throws {
        var didEmit = false
        var retryAfter: TimeInterval?

        do {
            let key = try await resolveAPIKey()
            let request = try makeRequest(
                path: "v1/messages",
                body: spec.makeBody(streaming: true),
                apiKey: key,
                betaFlags: spec.betaFlags,
                accept: "text/event-stream"
            )

            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AnthropicError.decoding("The response was not an HTTP response.")
            }

            guard (200..<300).contains(http.statusCode) else {
                retryAfter = http.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init)
                let body = await Self.drain(bytes, limit: 64_000)
                throw AnthropicError.fromResponseBody(
                    body,
                    status: http.statusCode,
                    requestID: http.value(forHTTPHeaderField: "request-id")
                )
            }

            var parser = SSEParser()
            var decoder = MessageStreamDecoder()
            var sawCompletion = false

            // Foundation's `lines` handles chunk boundaries and multi-byte UTF-8,
            // so the parser here only deals with well-formed lines.
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard let frame = parser.consume(line: line) else { continue }
                guard let event = try decoder.consume(frame) else { continue }
                if case .completed = event { sawCompletion = true }
                didEmit = true
                continuation.yield(event)
            }

            // Defensive: if the connection closed cleanly but `message_stop`
            // never arrived, hand back whatever was assembled rather than
            // dropping a turn's worth of work on the floor.
            if !sawCompletion {
                continuation.yield(.completed(decoder.message))
            }
        } catch let error as AnthropicError {
            throw AttemptFailure(underlying: error, didEmit: didEmit, retryAfter: retryAfter)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError {
            throw AttemptFailure(
                underlying: .transport(
                    message: urlError.localizedDescription,
                    isRetryable: Self.isRetryable(urlError)
                ),
                didEmit: didEmit,
                retryAfter: retryAfter
            )
        } catch {
            throw AttemptFailure(
                underlying: .transport(message: error.localizedDescription, isRetryable: false),
                didEmit: didEmit,
                retryAfter: retryAfter
            )
        }
    }

    // MARK: - Token counting

    /// Pre-flight token count, used to drive the context-fill meter.
    public func countTokens(_ spec: MessagesRequestSpec) async throws -> Int {
        let key = try await resolveAPIKey()
        let request = try makeRequest(
            path: "v1/messages/count_tokens",
            body: spec.makeTokenCountBody(),
            apiKey: key,
            betaFlags: [],
            accept: "application/json"
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AnthropicError.decoding("The response was not an HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AnthropicError.fromResponseBody(
                data,
                status: http.statusCode,
                requestID: http.value(forHTTPHeaderField: "request-id")
            )
        }
        guard let tokens = try JSONValue.decode(from: data)["input_tokens"]?.intValue else {
            throw AnthropicError.decoding("count_tokens returned no input_tokens field.")
        }
        return tokens
    }

    // MARK: - Plumbing

    private func resolveAPIKey() async throws -> String {
        let key = try await apiKeyProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw AnthropicError.missingAPIKey }
        return key
    }

    private func makeRequest(
        path: String,
        body: JSONValue,
        apiKey: String,
        betaFlags: [String],
        accept: String
    ) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(accept, forHTTPHeaderField: "accept")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if !betaFlags.isEmpty {
            request.setValue(betaFlags.joined(separator: ","), forHTTPHeaderField: "anthropic-beta")
        }
        request.httpBody = try body.encoded()
        return request
    }

    private static func drain(_ bytes: URLSession.AsyncBytes, limit: Int) async -> Data {
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= limit { break }
            }
        } catch {
            // A partial body still makes a better error message than none.
        }
        return data
    }

    private static func backoffNanoseconds(attempt: Int, retryAfter: TimeInterval?) -> UInt64 {
        if let retryAfter, retryAfter > 0 {
            return UInt64(min(retryAfter, 60) * 1_000_000_000)
        }
        let base = pow(2.0, Double(attempt - 1)) // 1s, 2s, 4s
        let jitter = Double.random(in: 0...0.5)
        return UInt64(min(base + jitter, 30) * 1_000_000_000)
    }

    private static func isRetryable(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut,
             .networkConnectionLost,
             .notConnectedToInternet,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .resourceUnavailable:
            return true
        default:
            return false
        }
    }

    /// Carries the retry decision out of a failed attempt.
    private struct AttemptFailure: Error {
        let underlying: AnthropicError
        let didEmit: Bool
        var retryAfter: TimeInterval?
    }
}
