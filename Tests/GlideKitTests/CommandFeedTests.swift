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
