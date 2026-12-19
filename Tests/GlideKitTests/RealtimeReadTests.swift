import XCTest
@testable import GlideKit

final class RealtimeReadTests:XCTestCase {
    func testDispatchAndSeal() throws {
        var stream = GlideRealtimeProvider.ReadSelection(allowed:["A, B","C"])
        XCTAssertEqual(try stream.append(#"{"sources":["A,"#),[])
        XCTAssertEqual(try stream.append(#" B","#),["A, B"])
        XCTAssertEqual(try stream.append(#""C"]}"#),["C"])
        XCTAssertEqual(try stream.finish(#"{"sources":["A, B","C"]}"#),[])
        XCTAssertThrowsError(try stream.finish(#"{"sources":["C","A, B"]}"#))
    }

    func testUnauthorizedAndDuplicate() {
        for args in [#"{"sources":["B"]}"#,#"{"sources":["A","A"]}"#,#"{"sources":[]}"#] {
            var stream = GlideRealtimeProvider.ReadSelection(allowed:["A"])
            XCTAssertThrowsError(try stream.finish(args))
        }
    }

    func testReceiptsInEitherOrder() throws {
        var reads = GlideDuplexEngine.Reads()
        reads.allowed = ["A","B","C"]
        try reads.request("A")
        try reads.request("B")
        _ = try reads.complete("B")
        XCTAssertThrowsError(try reads.seal(["B"]))
        try reads.seal(["A","B"])
        XCTAssertNil(reads.ready)
        XCTAssertThrowsError(try reads.request("C"))
        _ = try reads.complete("A")
        XCTAssertEqual(reads.ready,["A","B"])
    }
}
