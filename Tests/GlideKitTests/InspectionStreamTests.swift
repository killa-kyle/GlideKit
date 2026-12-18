import XCTest
@testable import GlideKit

final class InspectionStreamTests:XCTestCase {
    func testTerminalCannotReplaceOrDuplicateCalls() throws {
        let calls = ["a","b"].map {GlideFunctionStream.Call(id:$0,name:"read",arguments:Data("{}".utf8))}
        let items = calls.map {["type":"function_call","status":"completed","name":"read","arguments":"{}","call_id":$0.id]}
        try GlideInspectionStream.validate(["output":items],calls:calls)
        for bad in [[items[1],items[0]],[items[0]],[items[0],items[0]],[]] {
            XCTAssertThrowsError(try GlideInspectionStream.validate(["output":bad],calls:calls))
        }
        var changed = items
        changed[1]["arguments"] = "{\"id\":1}"
        XCTAssertThrowsError(try GlideInspectionStream.validate(["output":changed],calls:calls))
    }

    func testOneReplyPerCallThenFreshEvidence() throws {
        let now = ContinuousClock.now
        let reads = ["a","b"].map { id in
            GlideInspectionStream.Receipt(call:.init(id:id,name:"read",arguments:Data("{}".utf8)),
                received:now,started:now,finished:now,output:"result "+id)
        }
        let batch = GlideInspectionStream(receipts:reads,completed:now)
        let payload = try batch.replying(with:Data(#"[{"role":"user","content":"new observation"}]"#.utf8))
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with:payload) as? [[String:String]])
        XCTAssertEqual(items.compactMap {$0["call_id"]},["a","b"])
        XCTAssertEqual(items.compactMap {$0["output"]},["result a","result b"])
        XCTAssertEqual(items.last?["content"],"new observation")
        XCTAssertThrowsError(try batch.replying(with:payload))
    }

    @MainActor func testOnlyDistinctScopedWindowsCanOverlap() async throws {
        let scheduler = GlideCommandScheduler()
        try await scheduler.withInspection(target:"first") {
            try await scheduler.withInspection(target:"second") {
                for scope in ["first","second",nil] {
                    do {
                        try await scheduler.withInspection(target:scope) { XCTFail("Conflicting inspection") }
                        XCTFail("Expected pending inspection")
                    } catch GlideCommandScheduler.InspectionError.pending {}
                }
            }
            XCTAssertTrue(scheduler.isInspecting)
        }
        XCTAssertFalse(scheduler.isInspecting)
    }
}
