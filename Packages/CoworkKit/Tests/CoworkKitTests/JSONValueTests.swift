import XCTest
@testable import CoworkKit

/// The round-trip guarantee these tests protect: whatever the API sends in an
/// assistant turn must come back out unchanged when we echo it. A `thinking`
/// block whose `signature` is altered is rejected; a `server_tool_use` block
/// that gets dropped breaks the conversation.
final class JSONValueTests: XCTestCase {
    private func roundTrip(_ json: String) throws -> JSONValue {
        let value = try JSONValue.decode(from: json)
        let encoded = try value.encoded()
        return try JSONValue.decode(from: encoded)
    }

    func testThinkingBlockSurvivesRoundTrip() throws {
        let original = """
            {"type":"thinking","thinking":"Let me check the file first.","signature":"ErUBCkYIBRgCKkBd0/1a+Q=="}
            """
        let decoded = try JSONValue.decode(from: original)
        let again = try roundTrip(original)

        XCTAssertEqual(decoded, again)
        XCTAssertEqual(again["signature"]?.stringValue, "ErUBCkYIBRgCKkBd0/1a+Q==")
        XCTAssertEqual(again["thinking"]?.stringValue, "Let me check the file first.")
    }

    func testUnknownBlockTypeIsPreserved() throws {
        // A block type this build has never heard of must still survive, because
        // a closed enum here would silently drop it on the next request.
        let original = """
            {"type":"some_future_block","payload":{"nested":[1,2,3],"flag":true},"note":null}
            """
        let again = try roundTrip(original)

        XCTAssertEqual(again["type"]?.stringValue, "some_future_block")
        XCTAssertEqual(again["payload"]?["nested"]?.arrayValue?.count, 3)
        XCTAssertEqual(again["payload"]?["flag"]?.boolValue, true)
        XCTAssertEqual(again["note"], .null)
    }

    func testServerToolResultSurvivesRoundTrip() throws {
        let original = """
            {"type":"web_search_tool_result","tool_use_id":"srvtoolu_01","content":[\
            {"type":"web_search_result","title":"Example","url":"https://example.com/a?b=1&c=2"}]}
            """
        let again = try roundTrip(original)
        XCTAssertEqual(
            again["content"]?[0]?["url"]?.stringValue,
            "https://example.com/a?b=1&c=2"
        )
    }

    func testIntegersDoNotBecomeDoubles() throws {
        // `10.0` in a token count would be wrong on the wire and looks like a bug
        // in any log that shows it.
        let again = try roundTrip("""
            {"input_tokens":1024,"ratio":0.25}
            """)
        XCTAssertEqual(again["input_tokens"], .int(1024))
        XCTAssertEqual(String(decoding: try again.encoded(), as: UTF8.self).contains("1024.0"), false)
        XCTAssertEqual(again["ratio"]?.doubleValue, 0.25)
    }

    func testEncodingIsDeterministic() throws {
        // Prompt caching is a byte-prefix match, and Swift dictionaries have a
        // randomised iteration order. Without sorted keys the same logical system
        // prompt would serialise differently between runs and never hit cache.
        let value: JSONValue = [
            "zebra": 1,
            "alpha": ["nested": true, "beta": "x"],
            "middle": [1, 2, 3],
        ]
        let first = String(decoding: try value.encoded(), as: UTF8.self)
        let second = String(decoding: try value.encoded(), as: UTF8.self)

        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("{\"alpha\""), "keys should be sorted, got: \(first)")
    }

    func testLiteralSyntaxBuildsExpectedSchema() throws {
        let schema = Schema.object(
            properties: ["path": Schema.string("A path")],
            required: ["path"]
        )
        XCTAssertEqual(schema["type"]?.stringValue, "object")
        XCTAssertEqual(schema["properties"]?["path"]?["type"]?.stringValue, "string")
        XCTAssertEqual(schema["required"]?.arrayValue, [.string("path")])
        XCTAssertEqual(schema["additionalProperties"]?.boolValue, false)
    }

    func testAppendStringCreatesMissingKey() {
        var block: JSONValue = ["type": "text"]
        block.appendString("Hello", forKey: "text")
        block.appendString(", world", forKey: "text")
        XCTAssertEqual(block["text"]?.stringValue, "Hello, world")
    }
}
