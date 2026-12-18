import XCTest
@testable import GlideKit

final class EngineStreamTests:XCTestCase {
    typealias Stream = GlideEngineStream<Int,String>
    @MainActor func testFramesAndPacketsOverlapWithOrderedReceipts() async throws {
        let runtime = GlideExecutionRuntime()
        var receipts = [GlideCommandResult]()
        var frames = [GlideDeliveryTimeline.Frame]()
        var seen = [Stream.FrameID]()
        var gate:CheckedContinuation<Void,Never>?
        let link = Stream(runtime:runtime,send:{event in
            switch event {
            case .observation(let frame): frames.append(frame.timing)
            case .command(.result(let result)): receipts.append(result)
            default:break
            }
        },dispatch:{frame,command,attempt,ticket in
            seen.append(frame)
            if command == "first" {await withCheckedContinuation {gate = $0}}
            try ticket.post {attempt.markIssued()}
        })
        let first = try link.publish(1,captured:.now)
        let ids = try link.enqueue(["first"],sequence:0,frame:first)
        while gate == nil {await Task.yield()}
        let second = try await runtime.observe {try link.publish(2,captured:.now)}
        XCTAssertThrowsError(try link.enqueue(["duplicate"],sequence:0,frame:first))
        let next = try link.enqueue(["second","third"],sequence:1,frame:first)
        XCTAssertEqual(frames.last?.pending,1)
        XCTAssertTrue(receipts.isEmpty)
        gate?.resume()
        await link.flush()
        XCTAssertEqual(seen,[first,first,first])
        XCTAssertEqual(receipts.map(\.id),ids+next)
        XCTAssertThrowsError(try link.publish(3,captured:first.captured))
        try link.publish(4,captured:.now)
        XCTAssertEqual(frames.last?.issuedBeforeCapture,3)
        XCTAssertEqual(frames.last?.pending,0)
        let other = Stream(runtime:GlideExecutionRuntime(),send:{_ in},dispatch:{_,_,_,_ in XCTFail()})
        XCTAssertThrowsError(try other.enqueue(["stale"],sequence:0,frame:second))
    }

    @MainActor func testStopAccountsForActiveAndQueuedCommands() async throws {
        var receipts = [GlideCommandResult]()
        var ended = false
        var gate:CheckedContinuation<Void,Never>?
        let link = Stream(runtime:GlideExecutionRuntime(),send:{event in
            if case .command(.result(let receipt)) = event {receipts.append(receipt)}
            if case .stopped = event {ended = true}
        },dispatch:{_,command,attempt,ticket in
            XCTAssertEqual(command,"active")
            try ticket.post {attempt.markIssued()}
            await withCheckedContinuation {gate = $0}
            try ticket.check()
        })
        let frame = try link.publish(0,captured:.now)
        let ids = try link.enqueue(["active","skip"],sequence:0,frame:frame)
        while gate == nil {await Task.yield()}
        let queued = try link.enqueue(["later"],sequence:1,frame:frame)
        link.interrupt()
        gate?.resume()
        await link.flush()
        XCTAssertTrue(ended)
        XCTAssertEqual(receipts.map(\.id),ids+queued)
        XCTAssertEqual(receipts.map(\.status),[.interrupted,.skipped,.skipped])
        XCTAssertEqual(receipts.map(\.inputIssued),[true,false,false])
        XCTAssertThrowsError(try link.publish(1,captured:.now))
    }
}
