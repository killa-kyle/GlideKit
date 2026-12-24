import XCTest
import GlideHarness
@testable import GlideToolLoop

private actor RecoveryScript: GlideToolChoiceProvider {
    private var responses: [String]
    private(set) var invoked = 0
    init(_ responses: [String]) { self.responses = responses }

    func runTurn(
        toolChoice: GlideToolChoice, instructions: String, tools: [GlideToolDefinition],
        transcript: [GlideTranscriptItem], incremental: [GlideTranscriptItem],
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn {
        invoked += 1
        let text = responses.isEmpty ? "done" : responses.removeFirst()
        return .init(text: text, toolCalls: [])
    }
    func resetConnection() async {}
    func stop() async {}
}

private actor RecoveryTarget: GlideTurnVerifier {
    nonisolated let tools = [try! GlideToolDefinition(name: "inspect", description: "Read", parameters: [:], isReadOnly: true)]
    private var assessments: [GlideTurnAssessment]
    init(_ assessments: [GlideTurnAssessment]) { self.assessments = assessments }
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        .init(callID: call.id, output: "ok")
    }
    func beginTurn(goal: String, steering: Bool) async {}
    func completionConcern() async -> String? { nil }
    func assessment() async -> GlideTurnAssessment {
        guard !assessments.isEmpty else { return .complete }
        return assessments.removeFirst()
    }
}

private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = [String]()
    func record(_ event: GlideAgentEvent) {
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

final class ModelRecoveryTests: XCTestCase {
    func testHostAssessmentGivesBoundedFeedbackUnderModelOwnedCompletion() async {
        let provider = RecoveryScript(["I couldn't finish.", "Finished after retry."])
        let target = RecoveryTarget([
            .incomplete(reason: "No verified file at /tmp/out.txt.", pending: ["output:/tmp/out.txt"]),
            .complete
        ])
        let events = EventBox()
        let runtime = GlideAgentRuntime(provider: provider, executor: target,
            options: .init(instructions: "Test", maxStepsPerTurn: 4, modelOwnedCompletion: true)) { event in
                events.record(event)
            }
        await runtime.submit("Finish the task")
        let invoked = await provider.invoked
        let history = await runtime.transcript
        XCTAssertEqual(invoked, 2)
        XCTAssertEqual(events.items, ["finished:Finished after retry."])
        let feedback = history.compactMap { item -> String? in
            guard case .user(let text, _) = item, text.contains("[Execution feedback]") else { return nil }
            return text
        }
        XCTAssertEqual(feedback.count, 1)
        XCTAssertTrue(feedback[0].contains("No verified file at /tmp/out.txt."))
    }

    func testUnchangedPendingStopsAfterAllowance() async {
        let provider = RecoveryScript(["Still stuck.", "Still stuck again.", "Never reached."])
        let target = RecoveryTarget([
            .incomplete(reason: "Missing output.", pending: ["output:/tmp/out.txt"]),
            .incomplete(reason: "Missing output.", pending: ["output:/tmp/out.txt"])
        ])
        let events = EventBox()
        let runtime = GlideAgentRuntime(provider: provider, executor: target,
            options: .init(instructions: "Test", maxStepsPerTurn: 5, modelOwnedCompletion: true)) { event in
                events.record(event)
            }
        await runtime.submit("Finish the task")
        let invoked = await provider.invoked
        XCTAssertEqual(invoked, 2)
        XCTAssertEqual(events.items, ["incomplete:Missing output."])
    }

    func testProgressUnlocksNextRecoveryOnlyWhenPendingChanges() async {
        let provider = RecoveryScript(["First failure.", "Second failure.", "Complete."])
        let target = RecoveryTarget([
            .incomplete(reason: "Output A missing.", pending: ["output:/tmp/a.txt"]),
            .incomplete(reason: "Output A done; output B missing.", pending: ["output:/tmp/b.txt"]),
            .complete
        ])
        let events = EventBox()
        let runtime = GlideAgentRuntime(provider: provider, executor: target,
            options: .init(instructions: "Test", maxStepsPerTurn: 6, modelOwnedCompletion: true)) { event in
                events.record(event)
            }
        await runtime.submit("Finish both outputs")
        let invoked = await provider.invoked
        XCTAssertEqual(invoked, 3)
        XCTAssertEqual(events.items, ["finished:Complete."])
    }

    func testNeedsUserAssessmentStopsWithoutFeedback() async {
        let provider = RecoveryScript(["Which file should I use?", "Never reached."])
        let target = RecoveryTarget([.needsUser("Which file should I use?")])
        let events = EventBox()
        let runtime = GlideAgentRuntime(provider: provider, executor: target,
            options: .init(instructions: "Test", maxStepsPerTurn: 4, modelOwnedCompletion: true)) { event in
                events.record(event)
            }
        await runtime.submit("Finish the task")
        let invoked = await provider.invoked
        let history = await runtime.transcript
        XCTAssertEqual(invoked, 1)
        XCTAssertEqual(events.items, ["needsUser:Which file should I use?"])
        XCTAssertFalse(history.contains { item in
            guard case .user(let text, _) = item else { return false }
            return text.contains("[Execution feedback]")
        })
    }
}
