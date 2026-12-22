import XCTest
import GlideHarness
import GlideToolLoop
@testable import GlideOpenAI

final class ReceiptProjectionTests: XCTestCase {
    private func wire(_ result: GlideToolResult) throws -> [String] {
        let items = [GlideTranscriptItem.toolResult(result)]
        let response = try XCTUnwrap(GlideResponsesProvider.encodeItems(items).first)
        let chat = try XCTUnwrap(GlideChatAgentProvider.encodeMessages(instructions: "", items: items)
            .first { $0["role"] as? String == "tool" })
        XCTAssertEqual(response["call_id"] as? String, result.callID)
        XCTAssertEqual(chat["tool_call_id"] as? String, result.callID)
        let parts = response["output"] as? [[String: Any]]
        return [try XCTUnwrap(response["output"] as? String ?? parts?.first?["text"] as? String),
                try XCTUnwrap(chat["content"] as? String)]
    }

    func testSameVisibleTextDistinctExecutionOutcomes() throws {
        let results: [GlideToolResult] = [
            .init(callID: "a", output: "same"),
            .init(callID: "a", output: "same", isError: true),
            .init(callID: "a", output: "same", isError: true, interrupted: true),
            .init(callID: "a", output: "same", requiresReplan: true),
            .init(callID: "a", output: "same", effect: .pending(target: "PRIVATE", reason: "PRIVATE")),
            .init(callID: "a", output: "same", effect: .verified(target: "PRIVATE")),
            .init(callID: "a", output: "same", recovery: .blocked(scope: "PRIVATE", reason: "PRIVATE")),
            .init(callID: "a", output: "same", recovery: .uncovered(scope: "PRIVATE", reason: "PRIVATE")),
            .init(callID: "a", output: "same", recovery: .resumed(scope: "PRIVATE"))
        ]
        let encoded = try results.map(wire)
        for i in 0...1 {
            XCTAssertEqual(Set(encoded.map { $0[i] }).count, results.count)
            XCTAssertTrue(encoded.allSatisfy { $0[i].hasSuffix("same") && !$0[i].contains("PRIVATE") })
        }
    }
}

extension ReceiptProjectionTests {
    func testInterruptedPrefixAndSkippedTailSurviveReconnect() throws {
        let image = try GlideImageAttachment(label: "frame", jpeg: Data([255,216,255,255,217]))
        let issued = GlideToolResult(callID: "a", output: "Input issued", images: [image],
            isError: true, interrupted: true, effect: .pending(target: "PRIVATE", reason: "PRIVATE"),
            requiresReplan: true, facts: [.readback(window: 123456, characters: 8192)])
        let withheld = GlideToolResult(callID: "b", output: "Skipped", isError: true, interrupted: true, skipped: true)
        let results: [GlideTranscriptItem] = [.toolResult(issued), .toolResult(withheld)]
        for reconnect in [false, true] {
            let calls = ["a", "b"].map { GlideToolCall(id: $0, name: "act", arguments: Data("{}".utf8)) }
            let history = [GlideTranscriptItem.assistant(text: "", toolCalls: calls)] + results
            let event = try GlideResponsesProvider.buildCreateEvent(model: "test", reasoningEffort: nil,
                instructions: "", tools: [], items: reconnect
                    ? GlideTranscriptItem.pruningImages(history, keepingLatest: 0) : results,
                previousResponseID: reconnect ? nil : "prior")
            XCTAssertFalse(event.contains("PRIVATE"))
            XCTAssertFalse(event.contains("123456"))
            XCTAssertEqual(event.contains("input_image"), !reconnect)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(event.utf8)) as? [String: Any])
            let items = try XCTUnwrap(payload["input"] as? [[String: Any]])
            let outputs = items.filter { $0["type"] as? String == "function_call_output" }
            XCTAssertEqual(outputs.compactMap { $0["call_id"] as? String }, ["a", "b"])
            let texts = outputs.compactMap { item -> String? in
                item["output"] as? String ?? (item["output"] as? [[String: Any]])?.first?["text"] as? String
            }
            XCTAssertEqual(texts, [
                "[execution status=interrupted plan=invalidated effect=pending]\nInput issued",
                "[execution dispatch=skipped status=interrupted]\nSkipped"
            ])
        }
    }
}
