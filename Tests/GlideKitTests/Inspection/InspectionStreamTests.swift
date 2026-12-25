import XCTest
@testable import GlideCore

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

    func testVisualSourcesKeepOrderAndRejectAmbiguousLabels() throws {
        let a = GlideVisionInput.Source(label:"left",jpeg:Data([255,216,255,1,255,217]))
        let b = GlideVisionInput.Source(label:"right",jpeg:Data([255,216,255,2,255,217]))
        let parts = try GlideVisionInput(prompt:"compare",sources:[b,a]).content
        XCTAssertEqual(parts.compactMap {$0["text"]},["compare","right","left"])
        XCTAssertEqual(parts.compactMap {$0["image_url"]},[b,a].map {"data:image/jpeg;base64,"+$0.jpeg.base64EncodedString()})
        XCTAssertThrowsError(try GlideVisionInput(prompt:"compare",sources:[a,a]))
        XCTAssertThrowsError(try GlideVisionInput(prompt:"compare",sources:[a,.init(label:"x",jpeg:Data())]))
        XCTAssertThrowsError(try GlideVisionInput(prompt:"compare",sources:[]))
    }
}

extension InspectionStreamTests {
    func testEarlyImageCanFinishInAnyPosition() throws {
        let sources = (0..<3).map { i in
            GlideVisionInput.Source(label:"Window \(i)",jpeg:Data([255,216,255,UInt8(i),255,217]))
        }
        for i in sources.indices {
            let update = try GlideVisionInput(prompt:"compare",sources:sources,previouslySent:i)
            let labels = update.content.compactMap {$0["text"]}.dropFirst()
            XCTAssertEqual(labels.map {String($0.suffix(8))},sources.map(\.label))
            XCTAssertEqual(update.content.compactMap {$0["image_url"]},
                try GlideVisionInput(prompt:"compare",sources:sources.enumerated().filter {$0.offset != i}.map(\.element)).content.compactMap {$0["image_url"]})
        }
        XCTAssertThrowsError(try GlideVisionInput(prompt:"",sources:sources,previouslySent:3))
        XCTAssertThrowsError(try GlideVisionInput(prompt:"",sources:[.init(label:"X",jpeg:Data())],previouslySent:0))
    }
}
