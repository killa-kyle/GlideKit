import XCTest
@testable import GlideCore

final class CommandLinesTests:XCTestCase {
    typealias Object = [String:Any]
    func event(_ type:String,_ fields:Object)->Data {
        try! JSONSerialization.data(withJSONObject:fields.merging(["type":"response."+type]) {_,new in new})
    }
    func begin(_ format:GlideCommandLines.Format = .responses) throws -> GlideCommandLines {
        var stream = GlideCommandLines(allowing:["edit"],format:format)
        _ = try stream.receive(event("created",["response":["id":"turn"]]))
        _ = try stream.receive(event("output_item.added",["item":["role":"assistant","id":"m","type":"message"]]))
        return stream
    }
    func delta(_ text:String)->Data {
        event("output_text.delta",["item_id":"m","content_index":0,"delta":text])
    }
    func end(_ text:String)->Data {
        let item:Object = ["type":"message","role":"assistant","status":"completed","id":"m",
                           "content":[["type":"output_text","text":text]]]
        return event("completed",["response":["id":"turn","output":[item],"status":"completed",
                                               "usage":["total_tokens":70]] as Object])
    }
    let first = #"{"sequence":1,"name":"edit","arguments":{"text":"one\ntwo"}}"#
    let second = #"{"sequence":2,"name":"edit","arguments":{"text":"β"}}"#
    func testFragmentedAndFinal() throws {
        var stream = try begin()
        for c in first {XCTAssertTrue(try stream.receive(delta(String(c))).isEmpty)}
        XCTAssertEqual(try stream.receive(delta("\n"+second)).map(\.id),["1"])
        XCTAssertEqual(try stream.receive(end(first+"\n"+second)).map(\.id),["2"])
        XCTAssertEqual(stream.usage?.totalTokens,70)
        XCTAssertThrowsError(try stream.receive(end(first)))
    }
    func testNoReplay() throws {
        var stream = try begin()
        XCTAssertEqual(try stream.receive(delta(first+"\n"+second+"\n")).count,2)
        XCTAssertTrue(try stream.receive(end(first+"\n"+second+"\n")).isEmpty)
    }
    func testCommentaryCannotExecute() throws {
        var stream = GlideCommandLines(allowing:["edit"])
        _ = try stream.receive(event("created",["response":["id":"turn"]]))
        let extra = ["role":"assistant","id":"extra","type":"message","phase":"commentary"]
        _ = try stream.receive(event("output_item.added",["item":extra]))
        XCTAssertTrue(try stream.receive(event("output_text.delta",
            ["item_id":"extra","content_index":0,"delta":first+"\n"])).isEmpty)
        let final = ["role":"assistant","id":"m","type":"message","phase":"final_answer"]
        _ = try stream.receive(event("output_item.added",["item":final]))
        XCTAssertEqual(try stream.receive(delta(first+"\n")).map(\.id),["1"])
    }
    func testInvalidation() throws {
        for bad in [second,first+"\n"+first,first.replacingOccurrences(of:"edit",with:"delete"),
                    first.replacingOccurrences(of:":1,",with:":true,")] {
            var stream = try begin()
            XCTAssertThrowsError(try stream.receive(delta(bad+"\n")))
            XCTAssertThrowsError(try stream.receive(delta(first+"\n")))
        }
        var stream = try begin()
        _ = try stream.receive(delta(first+"\n"))
        XCTAssertThrowsError(try stream.receive(end(second)))
    }
}

extension CommandLinesTests {
    func chat(_ part:String,id:String = "turn",reason:String? = nil,role:String = "assistant") throws -> Data {
        let choice:Object = ["index":0,"delta":["role":role,"content":part],"finish_reason":reason as Any]
        return try JSONSerialization.data(withJSONObject:["id":id,"choices":[choice],"usage":["prompt_tokens":21]])
    }
    func testChatCommitsMultipleLinesBeforeStop() throws {
        var stream = GlideCommandLines(allowing:["edit"],format:.chatCompletions)
        XCTAssertTrue(try stream.receive(chat(first)).isEmpty)
        XCTAssertEqual(try stream.receive(chat("\n"+second+"\n")).map(\.id),["1","2"])
        XCTAssertFalse(stream.completed)
        XCTAssertTrue(try stream.receive(chat("",reason:"stop")).isEmpty)
        XCTAssertEqual(stream.usage?.inputTokens,21)
        XCTAssertTrue(stream.completed)
        XCTAssertThrowsError(try stream.receive(chat(first+"\n")))
    }
    func testChatCannotSpliceOrReplay() throws {
        for invalid in [try chat(second,id:"next"),try chat(second,reason:"length"),
                        try chat(second,role:"user"),try chat(first+"\n")] {
            var stream = GlideCommandLines(allowing:["edit"],format:.chatCompletions)
            XCTAssertEqual(try stream.receive(chat(first+"\n")).count,1)
            XCTAssertThrowsError(try stream.receive(invalid))
            XCTAssertThrowsError(try stream.receive(chat(second,reason:"stop")))
        }
    }
}

extension CommandLinesTests {
    func testStructuredTextCommitsAtObjectBoundary() throws {
        var stream = try begin(.responseCommandArray)
        let prefix = #"{"commands":["#
        let fragment = prefix + first.dropLast()
        for c in fragment {XCTAssertTrue(try stream.receive(delta(String(c))).isEmpty)}
        XCTAssertEqual(try stream.receive(delta("}")).map(\.id),["1"])
        XCTAssertEqual(try stream.receive(delta("," + second + "]}")).map(\.id),["2"])
        XCTAssertFalse(stream.completed)
        XCTAssertTrue(try stream.receive(end(prefix + first + "," + second + "]}")).isEmpty)
        XCTAssertTrue(stream.completed)
    }

    func testStructuredTextRejectsInvalidSequenceOrReplay() throws {
        let prefix = #"{"commands":["#
        for malformed in [prefix+second, prefix+first+","+first, prefix+first+"]}", prefix+first] {
            var stream = try begin(.responseCommandArray)
            XCTAssertThrowsError(try {
                _ = try stream.receive(delta(malformed))
                _ = try stream.receive(end(malformed + " "))
            }())
        }
        var stream = try begin(.responseCommandArray)
        _ = try stream.receive(delta(prefix + first))
        XCTAssertThrowsError(try stream.receive(end(prefix + first)))
    }
}
