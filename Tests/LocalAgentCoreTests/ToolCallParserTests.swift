import Foundation
import XCTest

@testable import LocalAgentCore

final class ToolCallParserTests: XCTestCase {
    struct Fixture: Decodable {
        struct Call: Decodable {
            let name: String
            let arguments: JSON
        }

        struct Case: Decodable {
            let name: String
            let format: String
            let output: String
            let text: String
            let reasoning: String?
            let calls: [Call]
            let malformed: Int
        }

        let tools: [ToolDefinition]
        let cases: [Case]
    }

    func loadFixture() throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tool-call-samples", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testFixtureSamples() throws {
        let fixture = try loadFixture()
        XCTAssertGreaterThanOrEqual(fixture.cases.count, 10)
        for sample in fixture.cases {
            let format = try XCTUnwrap(ToolCallFormat(rawValue: sample.format), sample.name)
            let parsed = ToolCallParser.parse(sample.output, format: format, tools: fixture.tools)
            XCTAssertEqual(parsed.text, sample.text, sample.name)
            XCTAssertEqual(parsed.toolCalls.map(\.name), sample.calls.map(\.name), sample.name)
            for (call, expected) in zip(parsed.toolCalls, sample.calls) {
                XCTAssertEqual(JSON.object(call.arguments), expected.arguments, sample.name)
            }
            XCTAssertEqual(parsed.malformed.count, sample.malformed, sample.name)
            if let reasoning = sample.reasoning {
                XCTAssertEqual(parsed.reasoning, reasoning, sample.name)
            }
        }
    }

    /// Streaming must give the same calls as parsing the whole output, for any chunking.
    func testStreamingMatchesWholeParse() throws {
        let fixture = try loadFixture()
        for sample in fixture.cases {
            let format = try XCTUnwrap(ToolCallFormat(rawValue: sample.format))
            for chunkSize in [1, 3, 7, 64] {
                var extractor = StreamingToolCallExtractor(format: format, tools: fixture.tools)
                var events: [GenerationEvent] = []
                var index = sample.output.startIndex
                while index < sample.output.endIndex {
                    let end = sample.output.index(index, offsetBy: chunkSize, limitedBy: sample.output.endIndex) ?? sample.output.endIndex
                    events += extractor.feed(String(sample.output[index..<end]))
                    index = end
                }
                events += extractor.finish()
                var text = ""
                var names: [String] = []
                var malformed = 0
                for event in events {
                    switch event {
                    case .text(let chunk): text += chunk
                    case .toolCall(let call): names.append(call.name)
                    case .malformedToolCall: malformed += 1
                    case .reasoning, .stats: break
                    }
                }
                let context = "\(sample.name) chunk=\(chunkSize)"
                XCTAssertEqual(names, sample.calls.map(\.name), context)
                XCTAssertEqual(malformed, sample.malformed, context)
                XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines), sample.text, context)
                // Markers must never leak into visible text.
                for marker in ["<tool_call>", "</tool_call>", "<|tool_call>", "[TOOL_CALLS]", "<|python_tag|>"] {
                    XCTAssertFalse(text.contains(marker), "\(context) leaked \(marker)")
                }
            }
        }
    }

    func testFormatForModelType() {
        XCTAssertEqual(ToolCallFormat.forModelType("gemma4_text"), .gemma4)
        XCTAssertEqual(ToolCallFormat.forModelType("gpt_oss"), .harmony)
        XCTAssertEqual(ToolCallFormat.forModelType("qwen3_5_moe"), .qwenXML)
        XCTAssertEqual(ToolCallFormat.forModelType("qwen3"), .hermesJSON)
        XCTAssertEqual(ToolCallFormat.forModelType("mistral"), .mistral)
        XCTAssertEqual(ToolCallFormat.forModelType("llama"), .llama3)
    }

    func testParseAnyFormatFindsCalls() {
        let parsed = ToolCallParser.parseAnyFormat("<|tool_call>call:list_dir{path:<|\"|>.<|\"|>}<tool_call|>")
        XCTAssertEqual(parsed.toolCalls.first?.name, "list_dir")
        XCTAssertEqual(ToolCallParser.parseAnyFormat("just text").text, "just text")
    }

    func testThinkingPrefilledByTemplate() {
        let (text, reasoning) = ToolCallParser.extractThinking("planning…</think>The answer.")
        XCTAssertEqual(reasoning, "planning…")
        XCTAssertEqual(text, "The answer.")
    }
}
