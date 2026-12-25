import XCTest
@testable import GlideCore

final class DecisionToolTests:XCTestCase {
    func testPreservesOriginalSchemaAndForcesOneCall() throws {
        let original = Data(#"{"model":"test","text":{"format":{"type":"json_schema","strict":true,"schema":{"type":"object","required":["action"]}}}}"#.utf8)
        let tool = GlideDecisionTool(name:"desktop")
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with:tool.body(original)) as? [String:Any])
        XCTAssertNil(request["text"])
        XCTAssertEqual(request["parallel_tool_calls"] as? Bool,false)
        let tools = try XCTUnwrap(request["tools"] as? [[String:Any]])
        XCTAssertEqual(tools.count,1)
        let schema = try XCTUnwrap(tools[0]["parameters"] as? [String:Any])
        XCTAssertEqual(schema["required"] as? [String],["action"])
        XCTAssertThrowsError(try tool.body(tool.body(original)))
    }

    func testContinuationBindsReceiptsAndImageOnce() throws {
        let parts = [["type":"input_text","text":"receipt and changed view"],["type":"input_image","image_url":"data:image/jpeg;base64,YQ=="]]
        let update = try JSONSerialization.data(withJSONObject:[["role":"user","content":parts] as [String:Any]])
        let reply = try GlideDecisionTool.reply(to:"c1",input:update)
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with:reply) as? [[String:Any]])
        XCTAssertEqual(items.count,1)
        XCTAssertEqual(items.first?["call_id"] as? String,"c1")
        XCTAssertEqual(items.first?["output"] as? [[String:String]],parts)
        XCTAssertThrowsError(try GlideDecisionTool.reply(to:"c1",input:reply))
    }

    func testTailCannotReplaceIssuedCommand() throws {
        let call = GlideFunctionStream.Call(id:"c",name:"desktop",arguments:Data("{}".utf8))
        let tail = #"{"response":{"id":"r","output":[{"type":"function_call","status":"completed","call_id":"c","name":"desktop","arguments":"{}"}]}}"#
        XCTAssertEqual(try GlideDecisionTool.completion(Data(tail.utf8),matches:call),"r")
        XCTAssertThrowsError(try GlideDecisionTool.completion(Data(tail.replacingOccurrences(of:"{}",with:"[]").utf8),matches:call))
    }
}
