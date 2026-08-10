import Foundation

/// One dispatched Server-Sent Events frame.
public struct SSEMessage: Sendable, Hashable {
    public let event: String?
    public let data: String

    public init(event: String?, data: String) {
        self.event = event
        self.data = data
    }
}

/// Turns SSE lines into frames, per the WHATWG event-stream rules we actually need.
///
/// Splitting the byte stream into lines is left to Foundation's
/// `AsyncLineSequence` (`URLSession.AsyncBytes.lines`), which already handles
/// chunk boundaries and multi-byte UTF-8 correctly. This type owns only the
/// field-parsing and dispatch logic, which is where the interesting behaviour —
/// and the tests — live.
public struct SSEParser: Sendable {
    private var eventName: String?
    private var dataLines: [String] = []

    public init() {}

    /// Feeds one line. Returns a frame when the line completes one (a blank
    /// line), otherwise `nil`.
    public mutating func consume(line: String) -> SSEMessage? {
        // A blank line dispatches whatever has accumulated.
        if line.isEmpty {
            guard eventName != nil || !dataLines.isEmpty else { return nil }
            let message = SSEMessage(event: eventName, data: dataLines.joined(separator: "\n"))
            eventName = nil
            dataLines.removeAll(keepingCapacity: true)
            return message
        }

        // Lines starting with a colon are comments. Anthropic uses these as
        // keep-alive heartbeats on long thinking turns.
        if line.hasPrefix(":") { return nil }

        let (field, value) = Self.splitField(line)
        switch field {
        case "event":
            eventName = value
        case "data":
            dataLines.append(value)
        default:
            // `id` and `retry` are unused by this API.
            break
        }
        return nil
    }

    /// Splits `field: value`, stripping exactly one optional space after the
    /// colon. A line with no colon is a field name with an empty value.
    private static func splitField(_ line: String) -> (field: String, value: String) {
        guard let colon = line.firstIndex(of: ":") else {
            return (line, "")
        }
        let field = String(line[line.startIndex..<colon])
        var value = line[line.index(after: colon)...]
        if value.first == " " {
            value = value.dropFirst()
        }
        return (field, String(value))
    }
}
