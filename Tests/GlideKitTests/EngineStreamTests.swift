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

extension EngineStreamTests {
    @MainActor func testSpeechRetiresInputButKeepsConnectionAndReceipts() async throws {
        typealias Channel = GlideInferenceChannel<Int,String>
        let barrier = GlideInterruption()
        var gate:CheckedContinuation<Void,Never>?
        var issued = [String]()
        let channel = Channel(runtime:GlideExecutionRuntime(interruption:barrier)) { _,command,attempt,ticket in
            try ticket.post {issued.append(command); attempt.markIssued()}
            if command == "active" {
                await withCheckedContinuation {gate = $0}
                try ticket.check()
            }
        }
        func packet(_ commands:[String]) -> Channel.Generation.Batch {
            let id = UUID()
            return .init(batch:0,updates:[.init(id:id,op:.begin),.init(id:id,op:.ready,command:commands)])
        }
        let old = channel.revision
        let first = try channel.observe(1,captured:.now,revision:old)
        let ids = try channel.receive(packet(["active","obsolete"]),for:first,revision:old)
        while gate == nil {await Task.yield()}
        try channel.audio(Data([1]),captured:.now,revision:old)
        let more = try channel.receive(packet(["queued"]),for:first,revision:old)
        barrier.interrupt()
        let new = try channel.beginSpeech()
        XCTAssertThrowsError(try channel.observe(2,captured:first.captured,revision:new))
        XCTAssertThrowsError(try channel.receive(packet(["late"]),for:first,revision:old))
        let next = try channel.observe(3,captured:.now,revision:new)
        try channel.audio(Data([2]),captured:.now,revision:new)
        XCTAssertThrowsError(try channel.receive(packet(["premature"]),for:next,revision:new))
        XCTAssertThrowsError(try channel.commitSpeech("late",revision:old))
        try channel.commitSpeech("correction",revision:new)
        let corrected = packet(["corrected"])
        let last = try channel.receive(corrected,for:next,revision:new)
        XCTAssertThrowsError(try channel.receive(corrected,for:next,revision:new))
        gate?.resume()
        await channel.flush()
        XCTAssertEqual(issued,["active","corrected"])
        _ = try channel.observe(4,captured:.now,revision:new)
        var receipts = [UUID]()
        var audio = [Data]()
        var seen = [Int]()
        for await event in channel.inputs {
            switch event {
            case .audio(_,_,let data): audio.append(data)
            case .delivery(_, .result(let receipt)): receipts.append(receipt.id)
            case .observation(_,_,let value,let timing):
                seen.append(value)
                if value == 4 {
                    XCTAssertEqual(timing.issuedBeforeCapture,2)
                    XCTAssertEqual(timing.pending,0)
                    channel.stop()
                }
            default:break
            }
        }
        XCTAssertEqual(Set(receipts),Set(ids+more+last))
        XCTAssertEqual(receipts.count,4)
        XCTAssertEqual(seen,[3,4])
        XCTAssertEqual(audio,[Data([2])])
    }
}

extension EngineStreamTests {
    @MainActor func testIndependentGenerationAndFrameBinding() async throws {
        typealias Channel = GlideInferenceChannel<Int,String>
        var issued = [String]()
        let channel = Channel(runtime:GlideExecutionRuntime()) { _,command,attempt,ticket in
            try ticket.post {issued.append(command);attempt.markIssued()}
        }
        let revision = try channel.steer("start")
        let first = try channel.observe(1,captured:.now,revision:revision)
        let a = UUID(), b = UUID()
        try channel.receive(.init(batch:0,updates:[.init(id:a,op:.begin),.init(id:a,op:.delta,append:"part")]),
                            for:first,revision:revision)
        let next = try channel.observe(2,captured:.now,revision:revision)
        let late = Channel.Generation.Batch(batch:1,updates:[.init(id:a,op:.ready,command:["wrong"])])
        XCTAssertThrowsError(try channel.receive(late,for:next,revision:revision))
        try channel.receive(.init(batch:0,updates:[.init(id:b,op:.begin),.init(id:b,op:.ready,command:["independent"])]),
                            for:next,revision:revision)
        await channel.flush()
        XCTAssertEqual(issued,["independent"])
        try channel.receive(.init(batch:1,updates:[.init(id:a,op:.cancelled)]),for:first,revision:revision)
        XCTAssertThrowsError(try channel.receive(late,for:first,revision:revision))
        channel.stop()
    }
}

extension EngineStreamTests {
    @MainActor func testWatchRetiresLateCompletion() async throws {
        let watch = GlideInferenceWatch()
        do {
            _ = try await watch.run {
                watch.observe(changed:true,after:.zero) {true}
                try? await Task.sleep(for:.seconds(1))
                return 1
            }
            XCTFail("Late completion accepted")
        } catch GlideInferenceWatch.Failure.superseded {}
        XCTAssertTrue(watch.superseded)
    }

    @MainActor func testWatchIgnoresTransientMismatch() async throws {
        let watch = GlideInferenceWatch()
        let value = try await watch.run {
            watch.observe(changed:true,after:.zero) {XCTFail();return true}
            watch.observe(changed:false) {false}
            await Task.yield()
            return 2
        }
        XCTAssertEqual(value,2)
        XCTAssertFalse(watch.superseded)
    }
}
