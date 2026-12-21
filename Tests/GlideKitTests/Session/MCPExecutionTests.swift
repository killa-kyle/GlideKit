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
