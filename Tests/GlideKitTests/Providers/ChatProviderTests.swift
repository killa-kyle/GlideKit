import XCTest
@testable import GlideCore

final class ChatProviderTests:XCTestCase {
    func testFragmentsAreProvisionalUntilCleanStop() throws {
        var parser = GlideChatProvider.Parser()
        XCTAssertNil(try parser.consume(": processing"))
        let line = #"data: {"choices":[{"index":0,"delta":{"content":"{\"command\":\"done\"}"},"finish_reason":null}]}"#
        guard case .delta(0,_) = try parser.consume(line) else {return XCTFail()}
        var partial = parser
        XCTAssertThrowsError(try partial.consume("data: [DONE]"))
        let stop = #"data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
        guard case .command(let object) = try parser.consume(stop) else {return XCTFail()}
        XCTAssertThrowsError(try parser.consume(stop))
        var single = GlideChatProvider.Parser()
        guard case .command = try single.consume(line.replacingOccurrences(of:"null",with:#""stop""#)) else {return XCTFail()}
        XCTAssertEqual(object["command"] as? String,"done")
        XCTAssertThrowsError(try parser.consume("data: [DONE]"))
    }

    func testSelectingRequiresASeparateReadExchange() throws {
        let line = #"data: {"choices":[{"index":0,"delta":{"content":"{\"sources\":[\"A\",\"B\"]}"},"finish_reason":"stop"}]}"#
        var regular = GlideChatProvider.Parser()
        XCTAssertThrowsError(try regular.consume(line))
        var reads = GlideChatProvider.Parser()
        guard case .command = try reads.consume(line,selecting:true) else {return XCTFail()}
        XCTAssertEqual(try JSONDecoder().decode([String:[String]].self,from:Data(reads.text.utf8))["sources"],["A","B"])
    }

    func testInvalidCompletionIsNeverPublished() {
        for line in [
            #"{"choices":[{"index":0,"delta":{},"finish_reason":"error"}],"error":{"type":"upstream"}}"#,
            #"{"choices":[{"index":0,"delta":{},"finish_reason":"length"}]}"#,
            #"{"choices":[{"index":0,"delta":{"refusal":"no"}}]}"#,
            #"{"choices":[{"index":0,"delta":{"tool_calls":[]}}]}"#
        ] {
            var parser = GlideChatProvider.Parser()
            XCTAssertThrowsError(try parser.consume("data: "+line))
        }
    }

    @MainActor func testRejectUntrustedEndpointAndOrphanedUpdates() async throws {
        let bad = URLRequest(url:URL(string:"http://example.org/chat")!)
        XCTAssertThrowsError(try GlideDuplexEngine(chatRequest:bad,model:"test"))
        let adapter = try GlideChatProvider(request:URLRequest(url:URL(string:"http://127.0.0.1:8080")!),
            model:"test",publish:{_ in XCTFail()},failed:{_ in XCTFail()})
        let update = ["type":"update","decision":UUID().uuidString,"evidence":UUID().uuidString]
        XCTAssertThrowsError(try adapter.receive(JSONEncoder().encode(update)))
    }
}
