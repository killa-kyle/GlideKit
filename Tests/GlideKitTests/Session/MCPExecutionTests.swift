import XCTest
@testable import GlideMCP

final class MCPExecutionTests: XCTestCase {
    @MainActor func testInterruptPreservesIssuedReceiptAndRejectsOverlap() async {
        let execution = GlideMCPExecution()
        let entered = expectation(description: "native dispatch")
        var calls = 0
        let running = Task {
            await execution.run("glide_computer") {
                calls += 1
                entered.fulfill()
                try? await Task.sleep(for: .seconds(3))
                return .init("sent", "issued", completed: 1, total: 1)
            }
        }
        await fulfillment(of: [entered], timeout: 1)
        let overlap = await execution.run("glide_computer") {
            calls += 1
            return .init("sent", "unexpected")
        }
        XCTAssertEqual(overlap.state, "busy")
        let cancellation = ContinuousClock.now
        running.cancel()
        let receipt = await running.value
        XCTAssertLessThan(cancellation.duration(to: .now), .seconds(1))
        XCTAssertEqual(receipt.completed, 1)
        XCTAssertEqual(receipt.message, "issued")
        XCTAssertEqual(calls, 1)
        let next = await execution.run("glide_validate") { .init("ok", "new generation") }
        XCTAssertEqual(next.state, "ok")
    }
}

extension MCPExecutionTests {
    func testReviewEndDistinguishesTimeoutFromCloseAndPreservesPartialInput() throws {
        let empty = GlideReviewEnd.expired.receipt()
        XCTAssertEqual(empty.reason, "approval_timeout")
        XCTAssertNil(empty.observations)
        XCTAssertNil(empty.pictures)
        XCTAssertEqual(GlideReviewEnd.dismissed.receipt().reason, "user_dismissed")
        let action = GlideCommandResult(id: UUID(), completed: false, inputIssued: true,
                                        captureToReadyMS: nil, readyToStartMS: 0, executionMS: 1)
        let partial = GlideReviewEnd.expired.receipt(total: 2, commands: [action])
        XCTAssertEqual(partial.commands?.first?.id, action.id)
        XCTAssertEqual(partial.completed, 0)
        XCTAssertEqual(partial.total, 2)
        XCTAssertFalse(partial.message.contains("No input"))
    }
}
