import XCTest
import GlideToolLoop
import GlideHarness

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
        XCTAssertEqual(tools.map(\.name), ["inspect"])
        if choices.count == 1 {
            let call = GlideToolCall(id: "one", name: "inspect", arguments: Data("{}".utf8))
            await onToolCall(call)
            return .init(text: "", toolCalls: [call])
        }
        if choices.count == 3 {
            guard case .user(let feedback, _) = incremental.last else {
                throw GlideAgentError.transport("Missing effect review")
            }
            XCTAssertFalse(feedback.contains("untrusted marker"))
            return .init(text: "reviewed", toolCalls: [])
        }
        guard case .toolResult(let result) = incremental.last else {
            throw GlideAgentError.transport("Missing receipt")
        }
        return .init(text: result.output, toolCalls: [])
    }
    func resetConnection() async {}
    func stop() async {}
}

private actor Reader: GlideToolExecutor {
    nonisolated let tools = [try! GlideToolDefinition(name: "inspect", description: "Read", parameters: [:], isReadOnly: true)]
    let pending: Bool
    init(pending: Bool = false) { self.pending = pending }
    var count = 0
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        count += 1
        return .init(callID: call.id, output: "readback",
                     effect: pending ? .pending(target: "file", reason: "untrusted marker") : nil,
                     nextObservations: ["inspect"])
    }
}

final class ModelCompletionTests: XCTestCase {
    func testPendingEffectsGetOneReviewWithoutRepeatingInput() async {
        let script = Script()
        let reader = Reader(pending: true)
        let runtime = GlideAgentRuntime(provider: script, executor: reader,
            options: .init(instructions: "Read", maxStepsPerTurn: 5, modelOwnedCompletion: true, reviewPendingEffects: true))
        await runtime.submit("Read")
        let count = await reader.count
        let history = await runtime.transcript
        XCTAssertEqual(count, 1)
        XCTAssertEqual(history.last, .assistant(text: "reviewed", toolCalls: []))
    }

    func testModelOwnsFinalTextAndReceivesOnlyOneReceipt() async {
        let script = Script()
        let reader = Reader()
        let runtime = GlideAgentRuntime(provider: script, executor: reader,
            options: .init(instructions: "Read", maxStepsPerTurn: 3, modelOwnedCompletion: true))
        await runtime.submit("Read")
        let calls = await reader.count
        let choices = await script.choices
        let history = await runtime.transcript
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(choices, [.auto, .auto])
        XCTAssertEqual(history.count, 4)
        XCTAssertEqual(history.last, .assistant(text: "readback", toolCalls: []))
    }
}
