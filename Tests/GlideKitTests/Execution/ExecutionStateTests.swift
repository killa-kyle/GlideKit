import XCTest
@testable import GlideCore

final class ExecutionStateTests:XCTestCase {
    @MainActor func testDecodeCrossingDispatchAndIndependentTargets() async throws {
        let runtime = GlideExecutionRuntime()
        let state = runtime.state
        let before = state.stamp(target:"source")
        var during:GlideExecutionState.Stamp?
        _ = try await runtime.submit(["input"]) { _,attempt,ticket in
            XCTAssertEqual(state.phase,.executing)
            XCTAssertEqual(state.pending,1)
            let sample = state.stamp(target:"source")
            during = sample
            XCTAssertEqual(state.admit(sample),.provisional)
            try ticket.post {attempt.markIssued()}
        }
        XCTAssertEqual(state.phase,.awaitingCapture)
        XCTAssertEqual(state.pending,0)
        XCTAssertEqual(state.terminal,1)
        XCTAssertEqual(state.classify(before),.stale)
        XCTAssertEqual(state.classify(try XCTUnwrap(during)),.stale)
        let floor = try XCTUnwrap(state.captureAfter)
        XCTAssertEqual(state.admit(state.stamp(target:"source",captured:floor)),.stale)
        let earlier = state.stamp(target:"source")
        let peer = state.stamp(target:"peer")
        try await Task.sleep(for:.milliseconds(1))
        XCTAssertEqual(state.admit(state.stamp(target:"source")),.current)
        XCTAssertEqual(state.classify(earlier),.stale)
        XCTAssertEqual(state.admit(peer),.current)
        XCTAssertEqual(state.phase,.idle)
        runtime.interrupt()
        XCTAssertEqual(state.classify(peer),.stale)
        XCTAssertEqual(state.revision,1)
        XCTAssertEqual(GlideExecutionRuntime().state.classify(state.stamp(target:"peer")),.stale)
    }

    @MainActor func testInterruptFromEntryFenceSkipsEveryCommand() async throws {
        var events = [Bool]()
        var runtime:GlideExecutionRuntime!
        runtime = GlideExecutionRuntime { active in
            events.append(active)
            if active {runtime.interrupt()}
        }
        defer {runtime = nil}
        do {
            _ = try await runtime.submit([1,2,3]) {_,_,_ in XCTFail("retired input ran")}
            XCTFail("missing cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(events,[true,false])
        XCTAssertEqual(runtime.state.pending,0)
        XCTAssertEqual(runtime.state.terminal,3)
        XCTAssertEqual(runtime.state.phase,.awaitingCapture)
    }

    @MainActor func testBufferedCaptureIsRejectedAfterHandoff() async throws {
        let runtime = GlideExecutionRuntime()
        let stream = GlideEngineStream<Int,String>(runtime:runtime,send:{_ in},dispatch:{_,_,attempt,ticket in
            try ticket.post {attempt.markIssued()}
        })
        let frame = try stream.publish(1,captured:.now)
        let buffered = ContinuousClock.now
        XCTAssertEqual(stream.admission(of:frame),.current)
        try stream.enqueue(["input"],sequence:0,frame:frame)
        XCTAssertEqual(stream.admission(of:frame),.provisional)
        let preview = try stream.publish(2,captured:.now)
        XCTAssertTrue(preview.isProvisional)
        XCTAssertEqual(stream.admission(of:preview),.provisional)
        await stream.flush()
        XCTAssertEqual(stream.admission(of:preview),.stale)
        XCTAssertThrowsError(try stream.publish(2,captured:buffered))
        let final = try stream.publish(3,captured:.now)
        XCTAssertEqual(stream.admission(of:final),.current)
        stream.interrupt()
        XCTAssertEqual(stream.admission(of:final),.stale)
    }
}
