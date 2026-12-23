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

extension MutationEvidenceTests {
    func testEditSpanPreservesOffsetsAcrossMultipleOperations() {
        let span = GlideEditSpan(original: "🌎\nold\nend", current: "🌎\none\ntwo\nend")
        XCTAssertEqual([span.offset, span.removed, span.inserted], [4, 2, 6])
        let all = GlideEditSpan(original: "start\nold\nend", current: "new")
        XCTAssertEqual(all.removed, all.originalLength)
        XCTAssertEqual(all.inserted, 3)
    }

    func testRepeatedPrefixAndSuffixNeverOverlap() {
        for (a, b, removed, inserted) in [("", "", 0, 0), ("aaa", "aaaa", 0, 1),
                                          ("aaaa", "aaa", 1, 0), ("aba", "abba", 0, 1),
                                          ("same", "same", 0, 0)] {
            let span = GlideEditSpan(original: a, current: b)
            XCTAssertEqual(span.removed, removed)
            XCTAssertEqual(span.inserted, inserted)
        }
    }
}
