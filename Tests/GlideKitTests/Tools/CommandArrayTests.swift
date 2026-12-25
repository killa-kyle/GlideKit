import XCTest
@testable import GlideCore

final class CommandArrayTests:XCTestCase {
    let item = ["type":"function_call","id":"i","name":"write","call_id":"c","arguments":""]
    let first = #"{"text":"β \" },]","nested":[{"x":1}]}"#
    let second = #"{"text":"next"}"#
    func event(_ type:String,_ fields:[String:Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject:fields.merging(["type":"response."+type,"output_index":0]) {a,_ in a})
    }
    func delta(_ part:String) throws -> Data {
        try event("function_call_arguments.delta",["item_id":"i","delta":part])
    }
    func testFragmentedCommandsAndNoReplay() throws {
        let text = #"{"commands":["# + first + "," + second + "]}"
        var stream = GlideCommandArray("write")
        _ = try stream.receive(event("output_item.added",["item":item]),completed:nil)
        var calls = [GlideFunctionStream.Call]()
        for char in text {
            calls += try stream.receive(delta(String(char)),completed:nil)
        }
        XCTAssertEqual(calls.map(\.id),["c#1","c#2"])
        XCTAssertEqual(calls.map(\.arguments),[Data(first.utf8),Data(second.utf8)])
        let done = try event("output_item.done",["item":item])
        let call = GlideFunctionStream.Call(id:"c",name:"write",arguments:Data(text.utf8))
        XCTAssertTrue(try stream.receive(done,completed:call).isEmpty)
        XCTAssertThrowsError(try stream.receive(done,completed:call))
    }
    func testInvalidEnvelopeAndSplicedTarget() throws {
        for bad in [try delta(#"{"other":[{}]}"#),try delta(#"{"commands":[true]}"#),
                    try event("function_call_arguments.delta",["item_id":"other","delta":"{}"])] {
            var stream = GlideCommandArray("write")
            _ = try stream.receive(event("output_item.added",["item":item]),completed:nil)
            XCTAssertThrowsError(try stream.receive(bad,completed:nil))
        }
    }
    func testRewrittenTailCannotCommitAgain() throws {
        var stream = GlideCommandArray("write")
        _ = try stream.receive(event("output_item.added",["item":item]),completed:nil)
        XCTAssertEqual(try stream.receive(delta(#"{"commands":[{}]}"#),completed:nil).count,1)
        let call = GlideFunctionStream.Call(id:"c",name:"write",arguments:Data(#"{"commands":[{},{}]}"#.utf8))
        XCTAssertThrowsError(try stream.receive(event("output_item.done",["item":item]),completed:call))
    }
}
