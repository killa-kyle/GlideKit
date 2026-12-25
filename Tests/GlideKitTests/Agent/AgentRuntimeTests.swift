import XCTest
import os
@testable import GlideCore

final class AgentRuntimeTests: XCTestCase {
    private actor MockProvider: GlideAgentProvider {
        struct ScriptedTurn: Sendable {
            let emitCalls: [@Sendable () async -> GlideToolCall]
            let delayAfterCallsMS: UInt64
            var rejection: GlideProviderRejection? = nil
            var socketErrorOnCancel = false
            let text: String
        }

        private var turns: [ScriptedTurn]
        private(set) var recordedIncrementals: [[GlideTranscriptItem]] = []
        private(set) var recordedTranscripts: [[GlideTranscriptItem]] = []
        private(set) var resetCount = 0
        private var stopped = false

        init(turns: [ScriptedTurn]) {
            self.turns = turns
        }

        func runTurn(
            instructions: String,
            tools: [GlideToolDefinition],
            transcript: [GlideTranscriptItem],
            incremental: [GlideTranscriptItem],
            onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
            onTextDelta: @escaping @Sendable (String) async -> Void,
            onFirstToken: @escaping @Sendable () async -> Void
        ) async throws -> GlideProviderTurn {
            guard !stopped else { throw GlideAgentError.cancelled }
            recordedTranscripts.append(transcript)
            recordedIncrementals.append(incremental)
            guard !turns.isEmpty else {
                return GlideProviderTurn(text: "Done.", toolCalls: [])
            }
            let next = turns.removeFirst()
            if let rejection = next.rejection { throw GlideAgentError.providerRejected(rejection, "private detail") }
            await onFirstToken()
            var emitted: [GlideToolCall] = []
            for makeCall in next.emitCalls {
                try Task.checkCancellation()
                let call = await makeCall()
                emitted.append(call)
                await onToolCall(call)
            }
            if next.delayAfterCallsMS > 0 {
                do { try await Task.sleep(for: .milliseconds(next.delayAfterCallsMS)) }
                catch {
                    if next.socketErrorOnCancel { throw URLError(.networkConnectionLost) }
                    throw error
                }
            }
            if !next.text.isEmpty {
                await onTextDelta(next.text)
            }
            return GlideProviderTurn(text: next.text, toolCalls: emitted)
        }

        func resetConnection() async { stopped = false; resetCount += 1 }
        func stop() async { stopped = true }
    }

    private actor MockExecutor: GlideRecoveryContext {
        var context: String?
        func recoveryContext() async -> String? { context }
        func offer(_ value: String) { context = value }
        let tools: [GlideToolDefinition]
        private let handler: @Sendable (GlideToolCall, GlideInterruption.Ticket) async -> GlideToolResult
        private(set) var executedIDs: [String] = []
        private(set) var executedBeforeTurnEnd: [String] = []

        init(handler: @escaping @Sendable (GlideToolCall, GlideInterruption.Ticket) async -> GlideToolResult) {
            self.tools = [try! GlideToolDefinition(name: "act", description: "Act", parameters: ["type": "object", "properties": [:]])]
            self.handler = handler
        }

        func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
            executedIDs.append(call.id)
            return await handler(call, ticket)
        }
    }

    func testStopWaitsForExplicitSubmitAndReconnectsWithFullHistory() async {
        let provider = MockProvider(turns: [
            .init(emitCalls: [], delayAfterCallsMS: 0, text: "Saved."),
            .init(emitCalls: [], delayAfterCallsMS: 0, text: "No more changes.")
        ])
        let executor = MockExecutor { call, _ in
            XCTFail("A stopped edit must not be replayed")
            return GlideToolResult(callID: call.id, output: "unexpected")
        }
        let runtime = GlideAgentRuntime(provider: provider, executor: executor,
            options: .init(instructions: "Do not repeat an edit."))
        await runtime.submit("Save")
        await runtime.stop()
        await runtime.submit("  ")
        let before = await provider.recordedIncrementals
        XCTAssertEqual(before.count, 1)
        await runtime.submit("Check only")
        let after = await provider.recordedIncrementals
        XCTAssertEqual(after.map(\.count), [1, 3])
        let transcript = await runtime.transcript
        XCTAssertEqual(transcript.count, 4)
    }

    func testStopDuringStreamingDoesNotReplayActionOnResume() async {
        let provider = MockProvider(turns: [
            .init(emitCalls: [{ GlideToolCall(id: "once", name: "edit", arguments: Data()) }],
                  delayAfterCallsMS: 5000, text: "Stale"),
            .init(emitCalls: [], delayAfterCallsMS: 0, text: "Resumed")
        ])
        let started = XCTestExpectation(description: "Edit started")
        started.assertForOverFulfill = true
        let executor = MockExecutor { call, _ in
            started.fulfill()
            return GlideToolResult(callID: call.id, output: "Edited")
        }
        let runtime = GlideAgentRuntime(provider: provider, executor: executor,
            options: .init(instructions: "Test"))
        let run = Task { await runtime.submit("Edit once") }
        await fulfillment(of: [started], timeout: 2)
        await runtime.stop()
        await run.value
        await runtime.submit("Check only")
        let history = await provider.recordedTranscripts
        let sent = await provider.recordedIncrementals
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(sent.last?.count, history.last?.count)
        let transcript = await runtime.transcript
        guard case .assistant(let reply, _) = transcript.last else { return XCTFail("Missing response") }
        XCTAssertEqual(reply, "Resumed")
    }

    func testPlanCreditLimitIsActionableAndTerminal() async {
        let code = "subscription_sharing_usage_limit_exceeded"
        for key in ["code", "type"] {
            XCTAssertEqual(GlideProviderRejection.classify("error", ["error":[key:code], "status":429]), .planUsageLimit)
        }
        XCTAssertEqual(GlideProviderRejection.classify("response.failed", ["response":["error":["code":code]]]), .planUsageLimit)
        XCTAssertEqual(GlideProviderRejection.classify("error", ["status":429]), .limit)
        XCTAssertEqual(GlideProviderRejection.classify("error", ["error":["code":"insufficient_quota"]]), .limit)
        let provider = MockProvider(turns:[.init(emitCalls:[], delayAfterCallsMS:0, rejection:.planUsageLimit, text:"")])
        let executor = MockExecutor { call,_ in XCTFail("unexpected execution"); return GlideToolResult(callID:call.id, output:"") }
        let seen = expectation(description:"typed limit")
        let runtime = GlideAgentRuntime(provider:provider, executor:executor, options:.init(instructions:"test"),
            onPlanUsageLimit: { message in
                XCTAssertTrue(message.contains("Connected App Limits"))
                XCTAssertFalse(message.contains("private detail"))
                seen.fulfill()
            }, onEvent: { event in
                if case .failed = event { XCTFail("duplicate terminal event") }
            })
        await runtime.submit("Check")
        await fulfillment(of:[seen],timeout:1)
        let calls = await provider.recordedTranscripts.count
        XCTAssertEqual(calls,1)
    }

    func testStreamingToolExecutionAndFollowUpContinuity() async throws {
        let provider = MockProvider(turns: [
            .init(
                emitCalls: [{ GlideToolCall(id: "c1", name: "act", arguments: Data("{}".utf8)) }],
                delayAfterCallsMS: 80,
                text: ""
            ),
            .init(emitCalls: [], delayAfterCallsMS: 0, text: "Handoff written."),
            .init(emitCalls: [], delayAfterCallsMS: 0, text: "Shortened version done.")
        ])

        let startedDuringStream = OSAllocatedUnfairLock(initialState: false)
        let executor = MockExecutor { call, _ in
            startedDuringStream.withLock { $0 = true }
            return GlideToolResult(callID: call.id, output: "ok")
        }

        let replies = OSAllocatedUnfairLock(initialState: [String]())
        let runtime = GlideAgentRuntime(
            provider: provider,
            executor: executor,
            options: .init(instructions: "Be helpful.")
        ) { event in
            if case .finished(let reply, _, _) = event {
                replies.withLock { $0.append(reply) }
            }
        }

        await runtime.submit("Write the handoff")
        XCTAssertTrue(startedDuringStream.withLock { $0 })
        XCTAssertEqual(replies.withLock { $0 }, ["Handoff written."])

        // Follow-up continues same persistent conversation with incremental input only.
        await runtime.submit("Now make it shorter")
        XCTAssertEqual(replies.withLock { $0 }, ["Handoff written.", "Shortened version done."])

        let incrementals = await provider.recordedIncrementals
        XCTAssertEqual(incrementals.count, 3)
        // Turn 2 incremental should contain ONLY the toolResult for c1.
        XCTAssertEqual(incrementals[1].count, 1)
        if case .toolResult(let r) = incrementals[1][0] {
            XCTAssertEqual(r.callID, "c1")
        } else {
            XCTFail("Expected toolResult incremental on turn 2")
        }
        // Turn 3 incremental should contain ONLY the new user message.
        XCTAssertEqual(incrementals[2].count, 1)
        if case .user(let text, _) = incrementals[2][0] {
            XCTAssertEqual(text, "Now make it shorter")
        } else {
            XCTFail("Expected user incremental on turn 3")
        }
    }

    func testBatchStopsOnFirstErrorAndAnswersAllCallIDs() async throws {
        let provider = MockProvider(turns: [
            .init(
                emitCalls: [
                    { GlideToolCall(id: "c1", name: "act", arguments: Data("{}".utf8)) },
                    { GlideToolCall(id: "c2", name: "act", arguments: Data("{}".utf8)) },
                    { GlideToolCall(id: "c3", name: "act", arguments: Data("{}".utf8)) }
                ],
                delayAfterCallsMS: 10,
                text: ""
            ),
            .init(emitCalls: [], delayAfterCallsMS: 0, text: "Recovered.")
        ])

        let executor = MockExecutor { call, _ in
            if call.id == "c1" {
                return GlideToolResult(callID: call.id, output: "Window occluded", isError: true)
            }
            return GlideToolResult(callID: call.id, output: "should not run")
        }

        let runtime = GlideAgentRuntime(
            provider: provider,
            executor: executor,
            options: .init(instructions: "Recover cleanly.")
        )

        await runtime.submit("Scroll and type")
        let executed = await executor.executedIDs
        XCTAssertEqual(executed, ["c1"])

        let transcript = await runtime.transcript
        let toolResults = transcript.compactMap { item -> GlideToolResult? in
            if case .toolResult(let r) = item { return r }
            return nil
        }
        XCTAssertEqual(toolResults.map(\.callID), ["c1", "c2", "c3"])
        XCTAssertTrue(toolResults[0].isError)
        XCTAssertTrue(toolResults[1].isError)
        XCTAssertTrue(toolResults[2].isError)
    }

    func testMidTaskSteeringPreservesCommittedToolReceipts() async throws {
        let provider = MockProvider(turns: [
            .init(
                emitCalls: [{ GlideToolCall(id: "c1", name: "act", arguments: Data("{}".utf8)) }],
                delayAfterCallsMS: 2000,
                text: ""
            ),
            .init(emitCalls: [], delayAfterCallsMS: 0, text: "Applied correction.")
        ])

        let c1Ran = XCTestExpectation(description: "c1 committed")
        let executor = MockExecutor { call, _ in
            c1Ran.fulfill()
            return GlideToolResult(callID: call.id, output: "Committed edit 1")
        }

        let finalReply = OSAllocatedUnfairLock(initialState: "")
        let runtime = GlideAgentRuntime(
            provider: provider,
            executor: executor,
            options: .init(instructions: "Test")
        ) { event in
            if case .finished(let reply, _, _) = event {
                finalReply.withLock { $0 = reply }
            }
        }

        let firstRun = Task { await runtime.submit("Initial task") }
        await fulfillment(of: [c1Ran], timeout: 2.0)
        // Give the worker a moment to store c1's receipt before steering.
        try await Task.sleep(for: .milliseconds(30))

        await runtime.submit("Actually, change the deadline to 9 AM")
        await firstRun.value

        XCTAssertEqual(finalReply.withLock { $0 }, "Applied correction.")
        let resets = await provider.resetCount
        XCTAssertGreaterThanOrEqual(resets, 1)

        // The committed tool result for c1 must be preserved in the transcript before the steered user message.
        let transcript = await runtime.transcript
        let hasCommittedReceipt = transcript.contains {
            if case .toolResult(let r) = $0 { return r.callID == "c1" && r.output == "Committed edit 1" }
            return false
        }
        XCTAssertTrue(hasCommittedReceipt)
    }

    func testImagePruningKeepsOnlyLatestScreenshots() throws {
        let validJPEG = Data([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0xff, 0xd9])
        let img1 = try GlideImageAttachment(label: "img1", jpeg: validJPEG)
        let img2 = try GlideImageAttachment(label: "img2", jpeg: validJPEG)
        let img3 = try GlideImageAttachment(label: "img3", jpeg: validJPEG)
        let img4 = try GlideImageAttachment(label: "img4", jpeg: validJPEG)

        let items: [GlideTranscriptItem] = [
            .user(text: "Start", images: [img1]),
            .toolResult(.init(callID: "1", output: "r1", images: [img2])),
            .toolResult(.init(callID: "2", output: "r2", images: [img3])),
            .toolResult(.init(callID: "3", output: "r3", images: [img4]))
        ]

        let pruned = GlideTranscriptItem.pruningImages(items, keepingLatest: 2)
        let remainingLabels = pruned.flatMap { item -> [String] in
            switch item {
            case .user(_, let imgs): return imgs.map(\.label)
            case .toolResult(let r): return r.images.map(\.label)
            case .assistant: return []
            }
        }
        XCTAssertEqual(remainingLabels, ["img3", "img4"])
    }
}

extension AgentRuntimeTests {
    func testAgentAloneTerminatesAndNeverDispatchesFinishAsInput() async {
        let finish = GlideToolCall(id: "end", name: "finish_task",
            arguments: Data(#"{"outcome":"completed","answer":"Found it","evidence":"Read destination"}"#.utf8))
        let provider = MockProvider(turns: [
            .init(emitCalls: [], delayAfterCallsMS: 0, text: "Done"),
            .init(emitCalls: [{ .init(id: "edit", name: "act", arguments: Data()) },
                              { .init(id: "mixed", name: finish.name, arguments: finish.arguments) },
                              { .init(id: "late", name: "act", arguments: Data()) }], delayAfterCallsMS: 0, text: ""),
            .init(emitCalls: [{ finish }], delayAfterCallsMS: 0, text: ""),
            .init(emitCalls: [], delayAfterCallsMS: 0, text: "I can't tell."),
            .init(emitCalls: [{ .init(id: "block", name: finish.name,
                arguments: Data(#"{"outcome":"blocked","answer":"Offline","evidence":"Connection refused"}"#.utf8)) }],
                delayAfterCallsMS: 0, text: "")
        ])
        let executor = MockExecutor { call, _ in .init(callID: call.id, output: "Saved") }
        let endings = OSAllocatedUnfairLock(initialState: [String]())
        let runtime = GlideAgentRuntime(provider: provider, executor: executor,
            options: .init(instructions: "", requiresFinishTool: true)) { event in
            switch event {
            case .finished(let text, _, _): endings.withLock { $0.append("success " + text) }
            case .incomplete(let text): endings.withLock { $0.append("blocked " + text) }
            default: break
            }
        }
        await runtime.submit("Read")
        await runtime.submit("Continue")
        let ids = await executor.executedIDs
        XCTAssertEqual(ids, ["edit"])
        XCTAssertEqual(endings.withLock { $0 }, ["success Found it", "blocked Offline"])
        let inputs = await provider.recordedIncrementals
        XCTAssertEqual(inputs.count, 5)
        if inputs.count == 5 {
            guard case .toolResult(let receipt) = inputs[3].first else { return XCTFail("Missing terminal receipt") }
            XCTAssertEqual(receipt.callID, "end")
        }
    }
}

extension AgentRuntimeTests {
    func testBlockerReviewIsBoundedAndAgentCanRecover() async {
        let blocked = GlideToolCall(id: "b", name: "finish_task",
            arguments: Data(#"{"outcome":"blocked","answer":"Unavailable","evidence":"No page"}"#.utf8))
        for recover in [true, false] {
            let provider = MockProvider(turns: [
                .init(emitCalls: [{ blocked }], delayAfterCallsMS: 0, text: ""),
                .init(emitCalls: [{ .init(id: "read", name: "act", arguments: Data()) }], delayAfterCallsMS: 0, text: ""),
                .init(emitCalls: [{ .init(id: "last", name: "finish_task", arguments: recover
                    ? Data(#"{"outcome":"completed","answer":"Found","evidence":"Read source"}"#.utf8)
                    : blocked.arguments) }], delayAfterCallsMS: 0, text: "")
            ])
            let executor = MockExecutor { call, _ in .init(callID: call.id, output: "Observed") }
            await executor.offer("Earlier control")
            let endings = OSAllocatedUnfairLock(initialState: [String]())
            let runtime = GlideAgentRuntime(provider: provider, executor: executor,
                options: .init(instructions: "", requiresFinishTool: true)) { event in
                switch event {
                case .finished(let text, _, _), .incomplete(let text): endings.withLock { $0.append(text) }
                default: break
                }
            }
            await runtime.submit("Find")
            XCTAssertEqual(endings.withLock { $0 }, [recover ? "Found" : "Unavailable"])
            let inputs = await provider.recordedIncrementals
            guard inputs.count == 3, case .toolResult(let receipt) = inputs[1].first else { return XCTFail() }
            XCTAssertTrue(receipt.output.contains("Earlier control"))
        }
    }
}

extension AgentRuntimeTests {
    func testInterruptedMutationDrainsBeforeContextAndSurvivesStopOrSteering() async {
        for stop in [false, true] {
            let provider = MockProvider(turns: [
                .init(emitCalls: [{ .init(id: "edit", name: "act", arguments: Data()) }],
                      delayAfterCallsMS: stop ? 0 : 2000, socketErrorOnCancel: true, text: ""),
                .init(emitCalls: [], delayAfterCallsMS: 0, text: "Confirmed")
            ])
            let started = XCTestExpectation(description: "dispatched")
            let order = OSAllocatedUnfairLock(initialState: [String]())
            let executor = MockExecutor { call, ticket in
                started.fulfill()
                while (try? ticket.check()) != nil { await Task.yield() }
                order.withLock { $0.append("drained") }
                return .init(callID: call.id, output: "Dispatched edit", isError: true, interrupted: true)
            }
            let runtime = GlideAgentRuntime(provider: provider, executor: executor, options: .init(instructions: "")) { event in
                if case .failed(let message) = event { XCTFail("Cancelled stream emitted failure: \(message)") }
            }
            let first = Task { await runtime.submit("Edit") }
            await fulfillment(of: [started], timeout: 2)
            if stop { await runtime.stop() }
            await runtime.submit("Check", contextProvider: {
                order.withLock { $0.append("snapshot") }
                return "Fresh window"
            })
            await first.value
            XCTAssertEqual(order.withLock { $0 }, ["drained", "snapshot"])
            let input = await provider.recordedTranscripts.last ?? []
            guard input.count >= 2, case .toolResult(let receipt) = input[input.count-2],
                  case .user(let text, _) = input.last else { return XCTFail("Missing receipt or update") }
            XCTAssertEqual(receipt.output, "Dispatched edit")
            XCTAssertTrue(text.contains("Earlier actions may already have taken effect"))
            XCTAssertTrue(text.hasSuffix("Fresh window"))
            let ids = await executor.executedIDs
            XCTAssertEqual(ids, ["edit"])
        }
    }
}
