import XCTest
import GlideKit

final class FunctionStreamTests:XCTestCase {
    private let created = Data(#"{"type":"response.created","response":{"id":"r"}}"#.utf8)
    private let done = Data(#"{"type":"response.completed","response":{"id":"r","status":"completed"}}"#.utf8)
    private func item(_ index:Int,_ id:String,_ status:String = "completed") -> Data {
        Data(#"{"type":"response.output_item.done","output_index":\#(index),"item":{"id":"i\#(index)","call_id":"\#(id)","name":"inspect","type":"function_call","status":"\#(status)","arguments":"{}"}}"#.utf8)
    }

    func testEarlyIndependentCalls() throws {
        var stream = GlideFunctionStream(allowing:["inspect"])
        _ = try stream.receive(created)
        for type in ["response.output_text.delta","response.function_call_arguments.delta","response.function_call_arguments.done"] {
            XCTAssertNil(try stream.receive(Data(#"{"type":"\#(type)","arguments":"{}"}"#.utf8)))
        }
        XCTAssertEqual(try stream.receive(item(1,"a"))?.id,"a")
        XCTAssertFalse(stream.completed)
        XCTAssertEqual(try stream.receive(item(2,"b"))?.id,"b")
        XCTAssertNil(try stream.receive(done))
        XCTAssertTrue(stream.completed)
        XCTAssertThrowsError(try stream.receive(item(3,"c")))
    }

    func testNoReplayOrCrossResponseAdmission() throws {
        for bad in [item(2,"a"),item(1,"b"),item(2,"b","in_progress"),
                    Data(#"{"type":"response.incomplete"}"#.utf8),
                    Data(#"{"type":"response.output_item.done","response_id":"other"}"#.utf8)] {
            var stream = GlideFunctionStream(allowing:["inspect"])
            _ = try stream.receive(created)
            _ = try stream.receive(item(1,"a"))
            XCTAssertThrowsError(try stream.receive(bad))
            XCTAssertThrowsError(try stream.receive(item(3,"c")))
        }
        var denied = GlideFunctionStream(allowing:[])
        _ = try denied.receive(created)
        XCTAssertThrowsError(try denied.receive(item(0,"x")))
    }
}
