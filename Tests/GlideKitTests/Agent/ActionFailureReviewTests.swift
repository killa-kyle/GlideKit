import XCTest
import GlideHarness
@testable import GlideToolLoop

final class ActionFailureReviewTests: XCTestCase {
    func testReviewOnceAndRespectRecovery() {
        let failed = GlideToolResult(callID: "a", output: "Click failed", isError: true)
        let ok = GlideToolResult(callID: "b", output: "done")
        var review = ActionFailureReview()
        review.record("perform_actions", failed)
        review.record("observe_window", ok)
        XCTAssertTrue(review.consume())
        review.record("perform_actions", failed)
        XCTAssertFalse(review.consume())
        review = .init()
        review.record("perform_actions", failed)
        review.record("perform_actions", ok)
        XCTAssertFalse(review.consume())
    }

    func testExclusions() {
        for (tool, message, interrupted) in [("needs_user", "", false), ("perform_actions", "Permission required", false),
            ("perform_actions", "User denied", false), ("perform_actions", "Interrupted", true)] {
            var review = ActionFailureReview()
            review.record("perform_actions", .init(callID: "1", output: "failed", isError: true))
            review.record(tool, .init(callID: "2", output: message, isError: true, interrupted: interrupted))
            XCTAssertFalse(review.consume())
        }
    }
}
private actor Script: GlideToolChoiceProvider {
    var choices = [GlideToolChoice]()
    func runTurn(
        toolChoice: GlideToolChoice, instructions: String, tools: [GlideToolDefinition],
        transcript: [GlideTranscriptItem], incremental: [GlideTranscriptItem],
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn {
        choices.append(toolChoice)
        XCTAssertEqual(tools.map(\.name), ["perform_actions"])
        if choices.count == 1 {
            let call = GlideToolCall(id: "one", name: "perform_actions", arguments: Data("{}".utf8))
            await onToolCall(call)
            return .init(text: "", toolCalls: [call])
        }
        return .init(text: choices.count == 2 ? "first" : "second", toolCalls: [])
    }
    func resetConnection() async {}
    func stop() async {}
}

private actor Reader: GlideToolExecutor {
    nonisolated let tools = [try! GlideToolDefinition(name: "perform_actions", description: "Read", parameters: [:], isReadOnly: false)]
    var count = 0
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        count += 1
        return .init(callID: call.id, output: "failed", isError: true)
    }
}


extension ActionFailureReviewTests {
    func testOnlySecondAnswerIsFinal() async {
        let finals = expectation(description: "final response")
        finals.assertForOverFulfill = true
        let runtime = GlideAgentRuntime(provider: Script(), executor: Reader(),
            options: .init(instructions: "Test", maxStepsPerTurn: 3, modelOwnedCompletion: true)) { event in
                if case .finished(let reply, _, _) = event {
                    XCTAssertEqual(reply, "second")
                    finals.fulfill()
                }
            }
        await runtime.submit("Test")
        await fulfillment(of: [finals], timeout: 2)
        let history = await runtime.transcript
        XCTAssertEqual(history.count, 6)
        guard history.count == 6 else { return }
        XCTAssertEqual(history[3], .assistant(text: "first", toolCalls: []))
        guard case .user(let note, _) = history[4] else { return XCTFail("Missing review") }
        XCTAssertTrue(note.hasPrefix("[Execution feedback]"))
        XCTAssertEqual(history[5], .assistant(text: "second", toolCalls: []))
    }
}
