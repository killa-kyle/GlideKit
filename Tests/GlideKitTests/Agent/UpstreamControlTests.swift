import XCTest
import GlideHarness
import GlideToolLoop
@testable import GlideOpenAI

private actor CrossAppProvider: GlideToolChoiceProvider {
    struct Turn {
        let calls: [GlideToolCall]
        let text: String
    }
    private var turns: [Turn]
    private(set) var incrementalPayloads: [[GlideTranscriptItem]] = []

    init(_ turns: [Turn]) { self.turns = turns }

    func runTurn(
        toolChoice: GlideToolChoice, instructions: String, tools: [GlideToolDefinition],
        transcript: [GlideTranscriptItem], incremental: [GlideTranscriptItem],
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn {
        incrementalPayloads.append(incremental)
        guard !turns.isEmpty else { return .init(text: "unexpected turn", toolCalls: []) }
        let turn = turns.removeFirst()
        for call in turn.calls { await onToolCall(call) }
        return .init(text: turn.text, toolCalls: turn.calls)
    }
    func resetConnection() async {}
    func stop() async {}
}

private actor CrossAppExecutor: GlideTurnVerifier {
    nonisolated let tools: [GlideToolDefinition] = [
        try! GlideToolDefinition(name: "perform_actions", description: "Act", parameters: ["type": "object"]),
        try! GlideToolDefinition(name: "observe_window", description: "Observe", parameters: ["type": "object"], isReadOnly: true)
    ]
    private let results: [String: GlideToolResult]
    private(set) var executed: [String] = []
    private(set) var assessmentCalls = 0

    init(_ results: [String: GlideToolResult]) { self.results = results }

    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        executed.append(call.id)
        return results[call.id] ?? .init(callID: call.id, output: "missing fixture", isError: true)
    }
    func beginTurn(goal: String, steering: Bool) async {}
    func completionConcern() async -> String? { "Host says outstanding output remains." }
    func assessment() async -> GlideTurnAssessment {
        assessmentCalls += 1
        return .incomplete(reason: "Host says outstanding output remains.", pending: ["output:/tmp/missing"])
    }
    func assessment(reply: String) async -> GlideTurnAssessment { await assessment() }
}

private final class EventCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ event: GlideAgentEvent) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case .finished(let reply, _, _): storage.append("finished:" + reply)
        case .incomplete(let reason): storage.append("incomplete:" + reason)
        case .needsUser(let question): storage.append("needsUser:" + question)
        case .failed(let reason): storage.append("failed:" + reason)
        default: break
        }
    }
    var items: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class UpstreamControlTests: XCTestCase {
    func testSkippedActionAndWrongOutcomeGoVerbatimToProviderAndModelDecidesNextStep() async throws {
        let skipped = GlideToolResult(
            callID: "call-preview",
            output: "Application: Preview | Window: \"diagram.png\" | window_id=101 | focused=true\nDispatch returned for 0/2 actions. Action 1 skipped: target window closed before dispatch. Action 2 skipped: depends on action 1.",
            isError: true, recovery: .blocked(scope: "101", reason: "target window closed"),
            requiresReplan: true, skipped: true
        )
        let wrongOutcome = GlideToolResult(
            callID: "call-notes",
            output: "Application: Notes | Window: \"Checklist\" | window_id=202 | focused=true\nDispatch returned for 1/1 actions.\n1. type \"Order checked\": dispatched\nFocused editor text: \"Order checked\".\nUncertainty: no checklist row changed was observed.",
            facts: [.readback(window: 202, characters: 13)]
        )
        let observed = GlideToolResult(
            callID: "call-textedit",
            output: "Application: TextEdit | Window: \"handoff.txt\" | window_id=303 | focused=true\nFocused editor text: \"Ready\"."
        )
        let executor = CrossAppExecutor(["call-preview": skipped, "call-notes": wrongOutcome, "call-textedit": observed])
        let provider = CrossAppProvider([
            .init(calls: [.init(id: "call-preview", name: "perform_actions", arguments: Data("{}".utf8))], text: ""),
            .init(calls: [.init(id: "call-notes", name: "perform_actions", arguments: Data("{}".utf8))], text: ""),
            .init(calls: [.init(id: "call-textedit", name: "observe_window", arguments: Data("{}".utf8))], text: ""),
            .init(calls: [], text: "I checked the checklist and handoff, but the requested note is still missing. I could not complete the task.")
        ])
        let events = EventCapture()
        let runtime = GlideAgentRuntime(provider: provider, executor: executor,
            options: .init(instructions: "Test", maxStepsPerTurn: 6, modelOwnedCompletion: true),
            onEvent: { events.add($0) })
        await runtime.submit("Complete the cross-app request")

        // Exact payload delivered to the provider for the skipped action.
        let payloads = await provider.incrementalPayloads
        let previewPayload = try XCTUnwrap(payloads[1].last)
        guard case .toolResult(let previewResult) = previewPayload else { return XCTFail("missing skipped tool payload") }
        XCTAssertEqual(previewResult.callID, "call-preview")
        XCTAssertEqual(previewResult.providerOutput,
            "[execution dispatch=skipped plan=invalidated input=blocked]\n" + skipped.output)
        XCTAssertEqual(previewResult.output, skipped.output)

        // Exact payload delivered for the successful dispatch with a wrong outcome.
        let notesPayload = try XCTUnwrap(payloads[2].last)
        guard case .toolResult(let notesResult) = notesPayload else { return XCTFail("missing wrong-outcome tool payload") }
        XCTAssertEqual(notesResult.callID, "call-notes")
        XCTAssertEqual(notesResult.providerOutput, wrongOutcome.output)
        XCTAssertEqual(notesResult.output, wrongOutcome.output)

        // Model selected the next step (another app) from the factual payload.
        let executed = await executor.executed
        XCTAssertEqual(executed, ["call-preview", "call-notes", "call-textedit"])
        XCTAssertEqual(payloads.count, 4)

        // No synthetic repair turn, reply override, finish veto, or host assessment call.
        let history = await runtime.transcript
        XCTAssertFalse(history.contains { item in
            guard case .user(let text, _) = item else { return false }
            return text.contains("[Execution feedback]")
        })
        XCTAssertEqual(history.filter { item in
            if case .user = item { return true }
            return false
        }.count, 1)
        let calls = await executor.assessmentCalls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(events.items, ["finished:I checked the checklist and handoff, but the requested note is still missing. I could not complete the task."])

        // Both provider adapters project the exact same factual payloads.
        let items: [GlideTranscriptItem] = [.toolResult(skipped), .toolResult(wrongOutcome)]
        let responseItems = GlideResponsesProvider.encodeItems(items)
        let responseOutputs = responseItems.compactMap { item -> String? in
            guard item["type"] as? String == "function_call_output" else { return nil }
            return item["output"] as? String
        }
        XCTAssertEqual(responseOutputs, [skipped.providerOutput, wrongOutcome.providerOutput])
        let chat = GlideChatAgentProvider.encodeMessages(instructions: "", items: items)
            .filter { $0["role"] as? String == "tool" }
        XCTAssertEqual(chat.compactMap { $0["content"] as? String }, [skipped.providerOutput, wrongOutcome.providerOutput])
    }

    func testMismatchAdmissionRemainsUpstreamAnswerWithoutHostVetoOrRepair() async {
        let skipped = GlideToolResult(callID: "c1", output: "Dispatch returned for 0/1 actions. Action 1 skipped: focus changed.",
                                      isError: true, requiresReplan: true, skipped: true)
        let executor = CrossAppExecutor(["c1": skipped])
        let provider = CrossAppProvider([
            .init(calls: [.init(id: "c1", name: "perform_actions", arguments: Data("{}".utf8))], text: ""),
            .init(calls: [], text: "The action was skipped; I could not finish the task.")
        ])
        let events = EventCapture()
        let runtime = GlideAgentRuntime(provider: provider, executor: executor,
            options: .init(instructions: "Test", maxStepsPerTurn: 5, modelOwnedCompletion: true),
            onEvent: { events.add($0) })
        await runtime.submit("Try the action")
        let calls = await executor.assessmentCalls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(events.items, ["finished:The action was skipped; I could not finish the task."])
        let history = await runtime.transcript
        XCTAssertFalse(history.contains { item in
            guard case .user(let text, _) = item else { return false }
            return text.contains("[Execution feedback]")
        })
        let payloads = await provider.incrementalPayloads
        XCTAssertEqual(payloads.count, 2)
    }
}
