import XCTest
@testable import GlideKit

final class ContinuousLoopTests: XCTestCase {
    func testChainUsesNewInputOnlyAfterCompletion() throws {
        let full = Data(#"{"input":[{"role":"user","content":"goal"}],"stream":true,"store":false}"#.utf8)
        let next = Data(#"[{"role":"user","content":"receipt"}]"#.utf8)
        for id in [nil,"response-1"] as [String?] {
            let text = try GlideContinuousLoop.create(full,previous:id,input:next)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any])
            XCTAssertEqual(object["type"] as? String,"response.create")
            XCTAssertNil(object["stream"])
            XCTAssertEqual(object["store"] as? Bool,false)
            XCTAssertEqual(object["previous_response_id"] as? String,id)
            let input = try XCTUnwrap(object["input"] as? [[String:String]])
            XCTAssertEqual(input.first?["content"],id == nil ? "goal" : "receipt")
        }
        XCTAssertThrowsError(try GlideContinuousLoop.create(full,previous:"r",input:Data("[]".utf8)))
    }

    func testReportCursorIncludesEveryLocalReceipt() throws {
        var session = GlideEngineSession(goal:"private goal")
        for index in 0..<7 {
            let turn = try session.submit(observation:"frame")
            try session.admit(.init(operation:.inspect,app:"Current"),for:turn)
            try session.report("report-\(index)",for:turn)
            XCTAssertThrowsError(try session.update(for:turn,since:0))
        }
        let turn = try session.submit(observation:"fresh frame")
        let update = try session.update(for:turn,since:1)
        XCTAssertTrue(update.contains("fresh frame"))
        XCTAssertFalse(update.contains("private goal"))
        XCTAssertFalse(update.contains("report-0"))
        for index in 1..<7 { XCTAssertTrue(update.contains("report-\(index)")) }
        XCTAssertThrowsError(try session.update(for:turn,since:8))
    }

    func testStopIsTerminal() async throws {
        let loop = GlideContinuousLoop()
        await loop.stop()
        do {
            _ = try await loop.exchange(session:.shared,request:URLRequest(url:URL(string:"wss://invalid.invalid")!),
                body:Data(),incrementalInput:Data()) { _ in }
            XCTFail()
        } catch GlideContinuousLoop.Failure.closed {}
    }
}
