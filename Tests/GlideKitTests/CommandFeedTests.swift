import XCTest
import GlideKit

final class CommandFeedTests:XCTestCase {
    private typealias Link = GlideProviderSession<String,String>
    private struct Record:Decodable {
        let id:UInt64
        let action:String
    }
    private static func decode(_ bytes:Data) throws -> (sequence:UInt64, command:String) {
        let row = try JSONDecoder().decode(Record.self,from:bytes)
        return (row.id,row.action)
    }

    @MainActor func testReceiptBeforeEndOfStream() async throws {
        var inputs = [String]()
        var completed = [UUID]()
        let session = try Link(instruction:"inspect") { event in
            if case .delivery(_, .result(let result)) = event {completed.append(result.id)}
        }
        defer {session.stop()}
        let frame = try session.observe("initial",captured:.now)
        var sent = [Link.Submission]()
        let feed = try session.commandFeed(on:frame,decode:Self.decode,
            driver:{ command,_,_ in inputs.append(command) },
            accepted:{ number,submission in
                XCTAssertEqual(number,UInt64(sent.count))
                sent.append(submission)
            })
        let line = Data(#"{"id":0,"action":"résumé"}"#.utf8)
        for byte in line {try feed.append(Data([byte]))}
        XCTAssertTrue(sent.isEmpty)
        try feed.append(Data("\r\n{\"id\":".utf8))
        let first = try XCTUnwrap(sent.first)
        _ = try await first.value()
        XCTAssertEqual(inputs,["résumé"])
        XCTAssertEqual(completed,[first.id])
        try feed.append(Data("1,\"action\":\"second\"}\n\n".utf8))
        try feed.finish()
        XCTAssertEqual(sent.count,2)
        let second = try XCTUnwrap(sent.last)
        _ = try await second.value()
        XCTAssertEqual(inputs,["résumé","second"])
        XCTAssertEqual(completed,[first.id,second.id])
        XCTAssertThrowsError(try feed.append(line))
    }

    @MainActor func testDuplicateInSingleChunkDoesNotEraseFirstReceipt() async throws {
        let session = try Link(instruction:"inspect") {_ in}
        defer {session.stop()}
        var sent = [Link.Submission]()
        var inputs = [String]()
        let frame = try session.observe("initial",captured:.now)
        let feed = try session.commandFeed(on:frame,first:7,decode:Self.decode,
            driver:{ command,_,_ in inputs.append(command) },accepted:{ _,item in sent.append(item) })
        let line = #"{"id":7,"action":"only once"}"# + "\n"
        XCTAssertThrowsError(try feed.append(Data((line+line).utf8)))
        XCTAssertThrowsError(try feed.append(Data(line.utf8)))
        XCTAssertEqual(sent.count,1)
        let first = try XCTUnwrap(sent.first)
        _ = try await first.value()
        XCTAssertEqual(inputs,["only once"])
    }

    @MainActor func testTruncatedAndSupersededCommandsNeverDispatch() async throws {
        let session = try Link(instruction:"inspect") {_ in}
        defer {session.stop()}
        let frame = try session.observe("source",captured:.now)
        let record = Data(#"{"id":0,"action":"old"}"#.utf8)
        let makeFeed: @MainActor () throws -> Link.CommandFeed = {
            try session.commandFeed(on:frame,decode:Self.decode,
                driver:{ _,_,_ in XCTFail("Unexpected dispatch") },accepted:{ _,_ in XCTFail("Unexpected admission") })
        }
        let incomplete = try makeFeed()
        try incomplete.append(record)
        XCTAssertThrowsError(try incomplete.finish())
        let stale = try makeFeed()
        try stale.append(record)
        try session.steer("different goal")
        XCTAssertThrowsError(try stale.append(Data([10])))
        XCTAssertThrowsError(try makeFeed())
    }
}

extension CommandFeedTests {
    @MainActor func testTargetChangedAfterAdmissionBeforeDriver() async throws {
        enum TargetError:Error {case changed}
        let session = try Link(instruction:"inspect") {_ in}
        defer {session.stop()}
        let frame = try session.observe("original",captured:.now)
        var current = true
        var queued:Link.Submission?
        let feed = try session.commandFeed(on:frame,decode:Self.decode,validate:{ _ in
            if !current {throw TargetError.changed}
        },driver:{ _,_,_ in XCTFail("Changed target received input") },
        accepted:{ _,submission in queued = submission })
        try feed.append(Data("{\"id\":0,\"action\":\"inspect\"}\n".utf8))
        try feed.finish()
        current = false
        let work = try XCTUnwrap(queued)
        do {
            _ = try await work.value()
            XCTFail("Missing rejection")
        } catch TargetError.changed {}
    }
}

extension CommandFeedTests {
    @MainActor func testQueuedTargetReplacedAndRestoredRequiresFreshEvidence() async throws {
        typealias Host = GlideProviderSession<[String:String],String>
        var results = [GlideCommandResult]()
        let host = try Host(instruction:"inspect",targets:{$0}) { event in
            if case .delivery(_, .result(let result)) = event {results.append(result)}
        }
        defer {host.stop()}
        let first = try host.observe(["doc":"one","other":"A"],captured:.now)
        var jobs = [Host.Submission]()
        var executed = [String]()
        func submit(_ source:Host.Frame) throws {
            let feed = try host.targetedCommandFeed(on:source,decode:Self.decode,target:{$0},
                driver:{ key,_,_,check in
                    try check()
                    executed.append(key)
                },accepted:{ _,job in jobs.append(job) })
            try feed.append(Data("{\"id\":0,\"action\":\"doc\"}\n".utf8))
            try feed.finish()
        }
        _ = try host.observe(["doc":"one","other":"B"],captured:.now)
        try host.requireTarget("doc",on:first)
        XCTAssertThrowsError(try host.requireTarget("other",on:first))
        try submit(first)
        try submit(first)
        _ = try host.observe([:],captured:.now)
        _ = try host.observe(["doc":"one"],captured:.now)
        XCTAssertThrowsError(try submit(first))
        for job in jobs {
            do {_ = try await job.value(); XCTFail("Obsolete command ran")} catch {}
        }
        XCTAssertTrue(executed.isEmpty)
        XCTAssertEqual(results.map(\.status),[.failed,.skipped])
        XCTAssertFalse(results.contains(where: \.inputIssued))
        let fresh = try await host.deliver(["doc":"one"],captured:.now).0
        try submit(fresh)
        let final = try XCTUnwrap(jobs.last)
        _ = try await final.value()
        XCTAssertEqual(executed,["doc"])
        XCTAssertEqual(results.map(\.id),jobs.map(\.id))
    }

    @MainActor func testTargetChangedDuringDriverSuspension() async throws {
        let session = try Link(instruction:"read",targets:{ ["doc":$0] }) {_ in}
        defer {session.stop()}
        let source = try session.observe("one",captured:.now)
        var pending:Link.Submission?
        let feed = try session.targetedCommandFeed(on:source,decode:Self.decode,target:{$0},
            driver:{ _,_,_,check in
                _ = try await session.deliver("two",captured:.now)
                try check()
                XCTFail("Changed target reached an effect")
            },accepted:{ _,job in pending = job })
        try feed.append(Data("{\"id\":0,\"action\":\"doc\"}\n".utf8))
        try feed.finish()
        let job = try XCTUnwrap(pending)
        do {_ = try await job.value(); XCTFail("Unexpected success")}
        catch Link.Channel.Failure.changedFrame {}
    }

    @MainActor func testLiveFeedRejectsLateRecordThenUsesNextObservation() async throws {
        let host = try Link(instruction:"read",targets:{["app":$0]}) { _ in }
        defer {host.stop()}
        let initial = try await host.deliver("A",captured:.now).0
        var rejected = [UInt64]()
        var received = [Link.Frame]()
        var sent = [Link.Submission]()
        var issued = [String]()
        let feed = try host.liveCommandFeed(decode:{ bytes in
            let row = try Self.decode(bytes)
            return (row.sequence,try XCTUnwrap(UUID(uuidString:row.command)),"app")
        },target:{$0},driver:{ command,_,_,check in
            try check()
            issued.append(command)
        },stale:{ index,_ in rejected.append(index) },accepted:{ _,frame,job in
            received.append(frame)
            sent.append(job)
        })
        func line(_ n:Int,_ frame:Link.Frame) -> Data {
            Data("{\"id\":\(n),\"action\":\"\(frame.id.uuidString)\"}\n".utf8)
        }
        let row = line(0,initial)
        try feed.append(row.dropLast())
        let newer = try host.observe("B",captured:.now)
        XCTAssertNil(host.deliveredFrame)
        try feed.append(Data([10]))
        try feed.append(line(1,newer))
        let latest = try await host.deliver("C",captured:.now).0
        try feed.append(line(2,initial)+line(3,latest))
        let first = try XCTUnwrap(sent.first)
        _ = try await first.value()
        let final = try await host.deliver("D",captured:.now).0
        try feed.append(line(4,final))
        try feed.finish()
        _ = try await XCTUnwrap(sent.last).value()
        XCTAssertEqual(rejected,[0,1,2])
        XCTAssertEqual(received,[latest,final])
        XCTAssertEqual(issued,["app","app"])
        try host.steer("new goal")
        XCTAssertNil(host.deliveredFrame)
    }

    @MainActor func testResumeAcrossCompletedRecordAndSplitScalar() async throws {
        let host = try Link(instruction:"inspect") {_ in}
        defer {host.stop()}
        let frame = try host.observe("source",captured:.now)
        var admitted = [Link.Submission]()
        var executed = [String]()
        let feed = try host.commandFeed(on:frame,decode:Self.decode,
            driver:{ action,_,_ in executed.append(action) },accepted:{ _,job in admitted.append(job) })
        let first = Data("{\"id\":0,\"action\":\"first\"}\r\n".utf8)
        let bytes = first + Data("{\"id\":1,\"action\":\"résumé\"}\n".utf8)
        let split = try XCTUnwrap(bytes.firstIndex(of:0xc3)) + 1
        try feed.append(bytes.prefix(split),at:0)
        _ = try await XCTUnwrap(admitted.first).value()
        XCTAssertEqual(executed,["first"])
        try feed.append(first,at:0)
        XCTAssertEqual(feed.nextOffset,split)
        try feed.append(bytes.dropFirst(first.count-3),at:first.count-3)
        try feed.append(bytes,at:0)
        XCTAssertEqual(feed.nextOffset,bytes.count)
        try feed.finish()
        _ = try await XCTUnwrap(admitted.last).value()
        XCTAssertEqual(admitted.count,2)
        XCTAssertEqual(executed,["first","résumé"])
    }

    @MainActor func testResumeRejectsConflictGapAndModeSwitch() async throws {
        let host = try Link(instruction:"inspect") {_ in}
        defer {host.stop()}
        let frame = try host.observe("source",captured:.now)
        func make() throws -> Link.CommandFeed {
            try host.commandFeed(on:frame,decode:Self.decode,driver:{ _,_,_ in XCTFail() },accepted:{ _,_ in XCTFail() })
        }
        for offset in [-1,0,2,Int.max] {
            let feed = try make()
            try feed.append(Data([123]),at:0)
            XCTAssertThrowsError(try feed.append(Data([125,10]),at:offset))
            XCTAssertThrowsError(try feed.append(Data([123]),at:0))
        }
        let ordinary = try make()
        try ordinary.append(Data([123]))
        XCTAssertThrowsError(try ordinary.append(Data([125]),at:1))
        let resumed = try make()
        try resumed.append(Data([123]),at:0)
        XCTAssertThrowsError(try resumed.append(Data([125])))
        let interrupted = try make()
        try interrupted.append(Data([123]),at:0)
        try host.steer("new instruction")
        XCTAssertThrowsError(try interrupted.append(Data([123]),at:0))
    }
}
