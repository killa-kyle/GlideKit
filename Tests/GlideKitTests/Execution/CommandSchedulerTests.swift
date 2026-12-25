import XCTest
@testable import GlideCore

final class CommandSchedulerTests: XCTestCase {
    @MainActor func testCommandBatchKeepsIdentityThroughInterruptedDispatch() throws {
        let batch = GlideCommandBatch(count:4)
        let ids = batch.ids
        XCTAssertEqual(Set(ids).count,4)
        func finish(_ i:Int,_ status:GlideCommandResult.Status) throws {
            try batch.finish(ids[i],status:status,issued:true,start:batch.ready.advanced(by:.milliseconds(7)),elapsed:.milliseconds(11))
        }
        XCTAssertThrowsError(try finish(1,.succeeded))
        try finish(0,.succeeded)
        XCTAssertThrowsError(try finish(0,.succeeded))
        try finish(1,.interrupted)
        batch.skipRemaining()
        XCTAssertTrue(batch.isClosed)
        XCTAssertThrowsError(try finish(2,.succeeded))
        let results = batch.results(captured:batch.ready.advanced(by:.milliseconds(-4)))
        XCTAssertEqual(results.map(\.id),ids)
        XCTAssertEqual(results.map(\.status),[.succeeded,.interrupted,.skipped,.skipped])
        XCTAssertEqual(results.map(\.inputIssued),[true,true,false,false])
        XCTAssertEqual(results.map(\.executionMS),[11,11,0,0])
        XCTAssertEqual(results.map(\.readyToStartMS),[7,7,0,0])
        XCTAssertEqual(results.first?.captureToReadyMS,4)
        let data = try JSONEncoder().encode(results)
        let decoded = try JSONDecoder().decode([GlideCommandResult].self,from:data)
        XCTAssertEqual(decoded.map(\.status),results.map(\.status))
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [[String:Any]])
        old[0].removeValue(forKey:"status")
        XCTAssertEqual(try JSONDecoder().decode(GlideCommandResult.self,from:JSONSerialization.data(withJSONObject:old[0])).status,.succeeded)
    }

    @MainActor func testRuntimeStreamsResultsAndInterruptsAcrossBothLanes() async throws {
        var fences:[Bool] = []
        let runtime = GlideExecutionRuntime {fences.append($0)}
        var ready = [UUID](), results = [GlideCommandResult]()
        let receive:(GlideExecutionRuntime.Event)->Void = {
            switch $0 {
            case .ready(let id): ready.append(id)
            case .result(let result): results.append(result)
            }
        }
        let active = GlideCommandBatch(count:2), queued = GlideCommandBatch(count:1)
        let run = Task { @MainActor in
            try await runtime.execute([active],onEvent:receive) { ticket in
                try ticket.check()
                try active.finish(active.ids[0],status:.succeeded,issued:true,start:.now,elapsed:.zero)
                try await Task.sleep(for:.seconds(10))
            }
        }
        try await waitUntil {results.count == 1}
        let next = Task { @MainActor in
            try await runtime.execute([queued],onEvent:receive) {_ in XCTFail("Queued input escaped")}
        }
        try await waitUntil {runtime.waitingCount == 1}
        let read = try await runtime.observe {runtime.isRunning}
        XCTAssertTrue(read)
        let pending = Task { @MainActor in
            try await runtime.observe {try await Task.sleep(for:.seconds(10))}
        }
        try await waitUntil {runtime.isInspecting}
        runtime.interrupt()
        for task in [run,next,pending] {
            do {try await task.value; XCTFail("Obsolete operation returned")} catch is CancellationError {}
        }
        XCTAssertEqual(fences,[true,false])
        XCTAssertEqual(ready,active.ids+queued.ids)
        XCTAssertEqual(results.count,3)
        XCTAssertEqual(Set(results.map(\.id)),Set(ready))
        XCTAssertEqual(results.map(\.status),[.succeeded,.skipped,.skipped])
        do {try await runtime.execute([active]) {_ in XCTFail("Reused ID")}; XCTFail("Reused batch")}
        catch GlideExecutionRuntime.Failure.reusedBatch {}
        let restart = try await runtime.observe {42}
        XCTAssertEqual(restart,42)
    }

    @MainActor func testHostCommandsStreamBeforeNextDispatch() async throws {
        enum Action {case move, click, type}
        let runtime = GlideExecutionRuntime()
        var results = [GlideCommandResult]()
        var ids = [UUID]()
        do {
            try await runtime.submit([Action.move,.click,.type],onEvent:{ event in
                switch event {
                case .ready(let id): ids.append(id)
                case .result(let result): results.append(result)
                }
            }) {action,attempt,ticket in
                XCTAssertEqual(ids.count,3)
                XCTAssertEqual(attempt.id,ids[attempt.index])
                XCTAssertEqual(results.count,attempt.index)
                try ticket.post {attempt.markIssued()}
                switch action {
                case .move: break
                case .click: throw CancellationError()
                case .type: XCTFail("Unexpected input after interruption")
                }
            }
            XCTFail("Expected interruption")
        } catch is CancellationError {}
        XCTAssertEqual(results.map(\.id),ids)
        XCTAssertEqual(results.map(\.status),[.succeeded,.interrupted,.skipped])
        XCTAssertEqual(results.map(\.inputIssued),[true,true,false])
    }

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
