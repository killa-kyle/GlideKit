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

    @MainActor func testInspectionOverlapsLeaseAndRejectsOtherRequest() async throws {
        let scheduler = GlideCommandScheduler()
        var finish: CheckedContinuation<String, Never>?
        let original = Task {
            try await scheduler.withInspection {
                await withCheckedContinuation { finish = $0 }
            }
        }
        try await waitUntil { finish != nil }
        try await scheduler.withLease {
            XCTAssertTrue(scheduler.isInspecting)
            do {
                try await scheduler.withInspection { XCTFail("Duplicate capture") }
                XCTFail("Duplicate admitted")
            } catch GlideCommandScheduler.InspectionError.pending {}
        }
        finish?.resume(returning: "original")
        let value = try await original.value
        XCTAssertEqual(value, "original")
        XCTAssertFalse(scheduler.isInspecting)
    }

    @MainActor func testCancelledInspectionCannotClearReplacement() async throws {
        let scheduler = GlideCommandScheduler()
        var old: CheckedContinuation<Void, Never>?
        var next: CheckedContinuation<Int, Never>?
        let retired = Task {
            try await scheduler.withInspection { await withCheckedContinuation { old = $0 } }
        }
        try await waitUntil { old != nil }
        scheduler.cancelInspection()
        let replacement = Task {
            try await scheduler.withInspection { await withCheckedContinuation { next = $0 } }
        }
        try await waitUntil { next != nil }
        old?.resume()
        do { try await retired.value; XCTFail("Stale completion") } catch is CancellationError {}
        XCTAssertTrue(scheduler.isInspecting)
        next?.resume(returning: 42)
        let value = try await replacement.value
        XCTAssertEqual(value,42)
    }

    @MainActor func testTimeoutReleasesSlotWhileNativeCallbackIsOutstanding() async throws {
        let scheduler = GlideCommandScheduler()
        var late: CheckedContinuation<Void, Never>?
        do {
            try await scheduler.withInspection(timeout:.milliseconds(100)) {
                await withCheckedContinuation { late = $0 }
            }
            XCTFail("Expected timeout")
        } catch GlideCommandScheduler.InspectionError.timeout {}
        XCTAssertFalse(scheduler.isInspecting)
        let callback = try XCTUnwrap(late)
        let value = try await scheduler.withInspection { callback.resume(); return 7 }
        XCTAssertEqual(value,7)
    }

    @MainActor func testStopCancelsInspectionAndCommandTogether() async throws {
        let scheduler = GlideCommandScheduler()
        let command = Task { try await scheduler.withLease { try await Task.sleep(for:.seconds(10)) } }
        let read = Task { try await scheduler.withInspection { try await Task.sleep(for:.seconds(10)) } }
        try await waitUntil { scheduler.isRunning && scheduler.isInspecting }
        scheduler.cancelAll()
        for job in [command,read] {
            do { try await job.value; XCTFail("Survived stop") } catch is CancellationError {}
        }
        XCTAssertFalse(scheduler.isRunning)
        XCTAssertFalse(scheduler.isInspecting)
    }
}
