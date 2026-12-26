import XCTest
import GlideToolLoop
import GlideHarness

private enum Drop: CaseIterable { case read, write, visible, cancelled, failedRead, secondDrop, pending }

private actor DropExecutor: GlideToolExecutor {
    nonisolated let tools: [GlideToolDefinition]
    let mode: Drop
    private(set) var count = 0
    init(_ mode: Drop) {
        self.mode = mode
        tools = [try! GlideToolDefinition(name: "test", description: "test", parameters: [:], isReadOnly: mode != .write)]
    }
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        count += 1
        return .init(callID: call.id, output: "live receipt", isError: mode == .failedRead,
                     effect: mode == .pending ? .pending(target: "input", reason: "uncertain") : nil)
    }
}

private actor DroppingProvider: GlideToolChoiceProvider {
    let host: DropExecutor
    var attempts = 0
    init(host: DropExecutor) { self.host = host }
    func runTurn(toolChoice: GlideToolChoice, instructions: String, tools: [GlideToolDefinition],
                 transcript: [GlideTranscriptItem], incremental: [GlideTranscriptItem],
                 onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
                 onTextDelta: @escaping @Sendable (String) async -> Void,
                 onFirstToken: @escaping @Sendable () async -> Void) async throws -> GlideProviderTurn {
        attempts += 1
        if attempts > 1 {
            XCTAssertEqual(transcript, incremental)
            guard case .toolResult(let receipt) = transcript.last else {
                XCTFail("Missing completed observation")
                throw CancellationError()
            }
            XCTAssertEqual(receipt.output, "live receipt")
            if host.mode != .secondDrop { return .init(text: "done", toolCalls: []) }
        }
        if host.mode == .visible { await onTextDelta("partial") }
        await onToolCall(.init(id: "item-\(attempts)", name: "test", arguments: Data("{}".utf8)))
        let deadline = ContinuousClock.now + .seconds(2)
        while await host.count < attempts {
            if ContinuousClock.now >= deadline { XCTFail("No dispatch"); throw CancellationError() }
            await Task.yield()
        }
        if host.mode == .cancelled { throw CancellationError() }
        throw GlideAgentError.transport("closed")
    }
    func resetConnection() async {}
    func stop() async {}
}

final class ReadReconnectTests: XCTestCase {
    func testResumeOnlyCompleteReadOnlyStreamOnce() async {
        for mode in Drop.allCases {
            let host = DropExecutor(mode)
            let provider = DroppingProvider(host: host)
            let runtime = GlideAgentRuntime(provider: provider, executor: host,
                options: .init(instructions: "test", maxStepsPerTurn: 4, modelOwnedCompletion: true))
            await runtime.submit("test")
            let attempts = await provider.attempts
            let actions = await host.count
            let history = await runtime.transcript
            XCTAssertEqual(attempts, mode == .read || mode == .secondDrop ? 2 : 1, "\(mode)")
            XCTAssertEqual(actions, mode == .secondDrop ? 2 : 1, "\(mode)")
            XCTAssertEqual(history.last == .assistant(text: "done", toolCalls: []), mode == .read, "\(mode)")
        }
    }
}
