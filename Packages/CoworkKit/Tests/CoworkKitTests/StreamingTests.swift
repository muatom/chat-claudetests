import XCTest
@testable import CoworkKit

final class SSEParserTests: XCTestCase {
    /// Feeds lines the way `URLSession.AsyncBytes.lines` would — already split,
    /// terminators stripped. Line splitting itself is Foundation's job.
    private func parse(_ lines: [String]) -> [SSEMessage] {
        var parser = SSEParser()
        return lines.compactMap { parser.consume(line: $0) }
    }

    func testDispatchesOnBlankLine() {
        let frames = parse([
            "event: message_start",
            #"data: {"type":"message_start"}"#,
            "",
        ])
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].event, "message_start")
        XCTAssertEqual(frames[0].data, #"{"type":"message_start"}"#)
    }

    func testIgnoresCommentHeartbeats() {
        // Anthropic sends `:` comments to hold the connection open during long
        // thinking turns; treating one as a frame would break the decoder.
        let frames = parse([
            ": keep-alive",
            "event: ping",
            #"data: {"type":"ping"}"#,
            "",
        ])
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].event, "ping")
    }

    func testJoinsMultipleDataLines() {
        let frames = parse([
            "event: x",
            "data: line one",
            "data: line two",
            "",
        ])
        XCTAssertEqual(frames.first?.data, "line one\nline two")
    }

    func testStripsExactlyOneSpaceAfterColon() {
        let frames = parse(["data:  two leading spaces", ""])
        XCTAssertEqual(frames.first?.data, " two leading spaces")
    }

    func testBlankLineWithNothingBufferedProducesNothing() {
        XCTAssertTrue(parse(["", "", ""]).isEmpty)
    }
}

final class MessageStreamDecoderTests: XCTestCase {
    private func frame(_ json: String) -> SSEMessage {
        SSEMessage(event: nil, data: json)
    }

    func testAssemblesTextAndThinking() throws {
        var decoder = MessageStreamDecoder()

        _ = try decoder.consume(frame(#"{"type":"message_start","message":{"id":"msg_1","model":"claude-opus-5","usage":{"input_tokens":120,"cache_read_input_tokens":40}}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Checking "}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"the file."}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"SIG=="}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_stop","index":0}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"All done"}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_stop","index":1}"#))
        _ = try decoder.consume(frame(#"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":37}}"#))

        let event = try decoder.consume(frame(#"{"type":"message_stop"}"#))
        guard case .completed(let message)? = event else {
            return XCTFail("expected a completed event, got \(String(describing: event))")
        }

        XCTAssertEqual(message.id, "msg_1")
        XCTAssertEqual(message.stopReason, "end_turn")
        XCTAssertEqual(message.content.count, 2)
        XCTAssertEqual(message.content[0]["thinking"]?.stringValue, "Checking the file.")
        XCTAssertEqual(message.content[0]["signature"]?.stringValue, "SIG==")
        XCTAssertEqual(message.plainText, "All done")

        // Input usage comes from message_start, output from message_delta.
        XCTAssertEqual(message.usage.inputTokens, 120)
        XCTAssertEqual(message.usage.cacheReadInputTokens, 40)
        XCTAssertEqual(message.usage.outputTokens, 37)
    }

    func testAssemblesToolInputFromPartialJSONFragments() throws {
        var decoder = MessageStreamDecoder()

        _ = try decoder.consume(frame(#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}"#))
        // Deliberately split mid-token — that is how the API actually chunks it.
        // Built through JSONValue so the fragments' own quotes get escaped for us.
        for fragment in [#"{"pa"#, #"th": "no"#, #"tes.md"}"#] {
            let payload: JSONValue = [
                "type": "content_block_delta",
                "index": 0,
                "delta": ["type": "input_json_delta", "partial_json": .string(fragment)],
            ]
            _ = try decoder.consume(frame(payload.compactString()))
        }
        _ = try decoder.consume(frame(#"{"type":"content_block_stop","index":0}"#))
        _ = try decoder.consume(frame(#"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#))

        let uses = decoder.message.toolUses
        XCTAssertEqual(uses.count, 1)
        XCTAssertEqual(uses[0].name, "read_file")
        XCTAssertEqual(uses[0].input["path"]?.stringValue, "notes.md")
    }

    func testToolWithNoArgumentsKeepsEmptyInput() throws {
        var decoder = MessageStreamDecoder()
        _ = try decoder.consume(frame(#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_2","name":"list_dir","input":{}}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_stop","index":0}"#))

        XCTAssertEqual(decoder.message.toolUses.first?.input, .object([:]))
    }

    func testTruncatedToolInputThrowsRatherThanCallingWithNoArguments() throws {
        var decoder = MessageStreamDecoder()
        _ = try decoder.consume(frame(#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_3","name":"write_file","input":{}}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\": \"a.t"}}"#))

        // Silently substituting `{}` here would make the model believe it called
        // write_file with no arguments. A visible failure is much safer.
        XCTAssertThrowsError(try decoder.consume(frame(#"{"type":"content_block_stop","index":0}"#)))
    }

    func testServerToolResultBlockIsKeptIntact() throws {
        var decoder = MessageStreamDecoder()
        _ = try decoder.consume(frame(#"{"type":"content_block_start","index":0,"content_block":{"type":"web_search_tool_result","tool_use_id":"srvtoolu_1","content":[{"type":"web_search_result","title":"T","url":"https://e.com"}]}}"#))
        _ = try decoder.consume(frame(#"{"type":"content_block_stop","index":0}"#))

        let block = decoder.message.content.first
        XCTAssertEqual(block?["type"]?.stringValue, "web_search_tool_result")
        XCTAssertEqual(block?["content"]?[0]?["url"]?.stringValue, "https://e.com")
        // Server tools run on Anthropic's side; the loop must not try to execute them.
        XCTAssertTrue(decoder.message.toolUses.isEmpty)
    }

    func testErrorFrameThrows() {
        var decoder = MessageStreamDecoder()
        XCTAssertThrowsError(
            try decoder.consume(frame(#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#))
        ) { error in
            guard case AnthropicError.streamError(let type, _)? = error as? AnthropicError else {
                return XCTFail("expected a streamError, got \(error)")
            }
            XCTAssertEqual(type, "overloaded_error")
        }
    }

    func testUnknownEventTypeIsIgnored() throws {
        var decoder = MessageStreamDecoder()
        XCTAssertNil(try decoder.consume(frame(#"{"type":"some_future_event"}"#)))
    }
}
