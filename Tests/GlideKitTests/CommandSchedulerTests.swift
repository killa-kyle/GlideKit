import XCTest
@testable import GlideKit

final class CommandSchedulerTests: XCTestCase {
    @MainActor private func waitUntil(_ ready: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while !ready() {
            if ContinuousClock.now >= limit { throw CancellationError() }
            await Task.yield()
        }
    }

    @MainActor func testStopRejectsLateResultAndDrainsBeforeReplacement() async throws {
        let scheduler = GlideCommandScheduler()
        var resume: CheckedContinuation<Void, Never>?
        var events: [String] = []
        let active = Task {
            try await scheduler.withLease {
                events.append("start")
                await withCheckedContinuation { resume = $0 }
                XCTAssertTrue(Task.isCancelled)
                events.append("cleanup")
                return "late success"
            }
        }
        try await waitUntil { resume != nil }
        let stale = Task { try await scheduler.withLease { events.append("stale") } }
        try await waitUntil { scheduler.waitingCount == 1 }
        scheduler.cancelAll()
        XCTAssertEqual(scheduler.waitingCount, 0)
        let replacement = Task { try await scheduler.withLease { events.append("replacement") } }
        try await waitUntil { scheduler.waitingCount == 1 }
        resume?.resume()
        do { _ = try await active.value; XCTFail("Late completion") } catch is CancellationError {}
        do { try await stale.value; XCTFail("Stale work executed") } catch is CancellationError {}
        try await replacement.value
        XCTAssertEqual(events, ["start", "cleanup", "replacement"])
        XCTAssertFalse(scheduler.isRunning)
    }

    @MainActor func testQueuedCancellationPreservesOrderBeyondSixteen() async throws {
        let scheduler = GlideCommandScheduler()
        var started = false
        let active = Task {
            try await scheduler.withLease {
                started = true
                try await Task.sleep(for: .seconds(30))
            }
        }
        try await waitUntil { started }
        var order: [Int] = []
        var work: [Task<Void, Error>] = []
        for index in 0..<20 {
            work.append(Task { try await scheduler.withLease { order.append(index) } })
            try await waitUntil { scheduler.waitingCount == index + 1 }
        }
        work[4].cancel()
        try await waitUntil { scheduler.waitingCount == 19 }
        active.cancel()
        do { try await active.value; XCTFail("Parent cancellation lost") } catch is CancellationError {}
        for (index,task) in work.enumerated() {
            do { try await task.value } catch is CancellationError { XCTAssertEqual(index,4) }
        }
        XCTAssertEqual(order, (0..<20).filter { $0 != 4 })
        XCTAssertFalse(scheduler.isRunning)
    }
}
