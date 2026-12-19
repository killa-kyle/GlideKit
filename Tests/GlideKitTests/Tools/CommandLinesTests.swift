import XCTest
@testable import GlideKit

final class CommandLinesTests:XCTestCase {
    typealias Object = [String:Any]
    func event(_ type:String,_ fields:Object)->Data {
        try! JSONSerialization.data(withJSONObject:fields.merging(["type":"response."+type]) {_,new in new})
    }
    func begin() throws -> GlideCommandLines {
        var stream = GlideCommandLines(allowing:["edit"])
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
