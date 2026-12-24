import XCTest
import GlideHarness

final class ExecutionTests: XCTestCase {
    func testInterruptInvalidatesOnlyOldInput() throws {
        let control = GlideInterruption()
        let old = control.ticket()
        var deliveries = 0
        try old.post { deliveries += 1 }
        control.interrupt()
        XCTAssertThrowsError(try old.post { deliveries += 1 })
        try control.ticket().post { deliveries += 1 }
        XCTAssertEqual(deliveries, 2)
    }
}

private actor Probe: GlideToolExecutor {
    nonisolated let tools = [try! GlideToolDefinition(name: "read", description: "", parameters: [:], isReadOnly: true)]
    var calls = [String]()
    var peak = 0
    var active = 0
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        calls.append(call.id)
        active += 1
        peak = max(active, peak)
        defer { active -= 1 }
        if call.name == "read" {
            try? await Task.sleep(for: .milliseconds(50))
        } else {
            for _ in 0..<200 {
                if (try? ticket.check()) == nil { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        return GlideToolResult(callID: call.id, output: "issued")
    }
}

extension ExecutionTests {
    func testOverlappingInspectionsAndInterruptedWrite() async throws {
        let probe = Probe()
        let session = GlideExecutionSession(executor: probe)
        let batch = session.begin()
        for name in ["read", "read", "write", "stale"].enumerated() {
            let call = GlideToolCall(id: String(name.offset), name: name.element, arguments: Data())
            await batch.enqueue(call)
            await batch.enqueueIfMissing(call)
        }
        for _ in 0..<200 {
            if await probe.calls.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        session.interrupt()
        let receipts = await session.drain(batch)
        let peak = await probe.peak
        XCTAssertEqual(peak, 2)
        XCTAssertEqual(receipts.map { $0.1.callID }.sorted(), ["0", "1", "2"])
        XCTAssertEqual(receipts.last?.1.output, "issued")
        let replay = await batch.replayReceipts()
        XCTAssertEqual(replay.map { $0.0.id }, ["0", "1", "2", "3"])
        XCTAssertEqual(replay.map { $0.1.skipped }, [false, false, false, true])
        XCTAssertEqual(replay.last?.1.interrupted, true)
        let executed = await probe.calls
        XCTAssertFalse(executed.contains("3"))
        XCTAssertTrue(session.interruptedMutation)
        XCTAssertNotNil(session.settleUntil)
        XCTAssertThrowsError(try batch.ticket.check())
        session.clearInterruption()
        XCTAssertNil(session.settleUntil)
        XCTAssertNoThrow(try session.begin().ticket.check())
    }
}

extension ExecutionTests {
    func testRejectedResolutionPreservesPreviousDispatches() {
        var batch = GlideActionProgress(total: 3)
        batch.begin()
        batch.returned()
        batch.begin()
        batch.rejectedBeforeDispatch()
        XCTAssertEqual(batch.receipt, "Dispatch returned for 1/3 actions. Actions 2-3 skipped.")
    }

    func testPartialDispatchDistinguishesRejectedAndUncertainInput() {
        var batch = GlideActionProgress(total: 2)
        batch.begin()
        XCTAssertTrue(batch.partialDispatch)
        batch.rejectedBeforeDispatch()
        XCTAssertFalse(batch.partialDispatch)
        batch.begin()
        batch.returned()
        batch.begin()
        batch.rejectedBeforeDispatch()
        XCTAssertTrue(batch.partialDispatch)
        batch.begin()
        batch.returned()
        XCTAssertFalse(batch.partialDispatch)
    }

    func testBatchBoundariesDoNotClaimAnEffect() {
        var batch = GlideActionProgress(total: 3)
        XCTAssertTrue(batch.receipt.contains("Actions 1-3 skipped"))
        batch.begin()
        batch.returned()
        XCTAssertEqual(batch.receipt, "Dispatch returned for 1/3 actions. Actions 2-3 skipped.")
        batch.begin()
        XCTAssertEqual(batch.receipt, "Dispatch returned for 1/3 actions. Action 2 may have taken effect. Action 3 skipped.")
        batch.returned()
        batch.begin()
        batch.returned()
        XCTAssertEqual(batch.receipt, "Dispatch returned for 3/3 actions.")
    }
}
