import XCTest
import GlideHarness

final class MutationEvidenceTests: XCTestCase {
    func testLateCaptureCannotReplaceNewerEvidence() {
        var a = GlideCaptureGeneration()
        let b = GlideCaptureGeneration()
        let first = a.token
        a.retire()
        let second = a.token
        a.retire()
        XCTAssertFalse(a.accepts(first))
        XCTAssertFalse(a.accepts(second))
        XCTAssertTrue(a.accepts(a.token))
        XCTAssertFalse(a.accepts(b.token))
    }

    func testSelectionAndExistingText() throws {
        let edit = try XCTUnwrap(GlideTextMutation(before: "🌍 old new", selection: NSRange(location: 3, length: 3), input: "new"))
        XCTAssertTrue(edit.alreadyPresent)
        XCTAssertEqual(edit.outcome(after: nil), .uncertain)
        XCTAssertEqual(edit.outcome(after: "🌍 old new"), .unchanged)
        XCTAssertEqual(edit.outcome(after: "🌍 old newnew"), .different)
        XCTAssertEqual(edit.outcome(after: "🌍 new new"), .applied)
        XCTAssertNil(GlideTextMutation(before: "🌍", selection: NSRange(location: 1, length: 0), input: "x"))
        XCTAssertNil(GlideTextMutation(before: "a", selection: NSRange(location: NSNotFound, length: 1), input: "x"))
    }
}
