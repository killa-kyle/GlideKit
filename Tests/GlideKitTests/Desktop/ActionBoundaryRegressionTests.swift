import XCTest
@testable import GlideMac

final class ActionBoundaryRegressionTests: XCTestCase {
    @MainActor private func actions(_ json: String) throws -> [MacAgentHost.UIAction] {
        try JSONDecoder().decode([MacAgentHost.UIAction].self, from: Data(json.utf8))
    }

    @MainActor func testBatchLimitIsMeasuredInUTF8EvenAfterValidInput() async throws {
        let limit = String(repeating: "🟢", count: 4096)
        let prefix = #"[{"type":"click","x":0,"y":0},{"type":"type","text":""#
        let suffix = #""}]"#
        try MacAgentHost.validateBatch(actions(prefix + limit + suffix))
        let over = try actions(prefix + limit + "a" + suffix)
        XCTAssertThrowsError(try MacAgentHost.validateBatch(over)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Action 2:"))
            XCTAssertFalse(error.localizedDescription.contains("🟢"))
        }
    }

    @MainActor func testInvalidTailCannotHideBehindValidCoordinatesOrAliases() async throws {
        for tail in [
            #"{"type":"scroll","dy":1,"delta_x":1e30}"#,
            #"{"type":"scroll","dy":0.5}"#,
            #"{"type":"scroll","x":0,"direction":"down"}"#,
            #"{"type":"drag","from_x":0,"from_y":0,"to_x":10}"#,
            #"{"type":"click_label","x":0,"label":"Confirm"}"#,
            #"{"type":"click","x":0,"y":0,"label":"Confirm"}"#
        ] {
            let batch = try actions(#"[{"type":"hold","key":"shift"},{"type":"release"},"# + tail + "]")
            XCTAssertThrowsError(try MacAgentHost.validateBatch(batch), tail) { error in
                XCTAssertTrue(error.localizedDescription.contains("Action 3:"))
            }
        }
    }

    @MainActor func testModifiedCommitAndGlobalShortcutsCannotEscapeNameEditor() async throws {
        let batch = try actions(#"""
        [
            {"type":"key","key":"return","modifiers":["command"]},
            {"type":"key","key":"escape","modifiers":["shift"]},
            {"type":"key","key":"a","modifiers":["command","shift"]},
            {"type":"key","key":"s","modifiers":["command"]},
            {"type":"key","key":"n","modifiers":["command"]},
            {"type":"key","key":"a"}
        ]
        """#)
        try MacAgentHost.validateBatch(batch)
        for action in batch {
            XCTAssertFalse(action.endsNameEditing)
            XCTAssertFalse(action.validInNameEditor)
        }
        XCTAssertTrue(batch[4].needsFreshEditor)
        XCTAssertFalse(batch[0].needsFreshEditor)
    }

    func testRevisionJustBeforeDeadlineRestartsQuietPeriod() {
        var gate = ObservationSettle(revision: 0)
        XCTAssertFalse(gate.ready(revision: 1, elapsed: .milliseconds(1)))
        XCTAssertFalse(gate.ready(revision: 1, elapsed: .milliseconds(99)))
        XCTAssertFalse(gate.ready(revision: 2, elapsed: .milliseconds(100)))
        XCTAssertFalse(gate.ready(revision: 2, elapsed: .milliseconds(169)))
        XCTAssertTrue(gate.ready(revision: 2, elapsed: .milliseconds(170)))
        XCTAssertFalse(gate.ready(revision: 3, elapsed: .milliseconds(171)))
    }

    func testIncompleteReadbackCannotRevalidateAnOldBinding() {
        typealias Read = MacAgentHost.Readback
        for partial in ["", "Title\n[Note: AX tree partially scanned at deadline]"] {
            XCTAssertEqual(Read.compare(partial, "Title"), .unavailable)
            XCTAssertEqual(Read.compare("Title", partial), .unavailable)
            XCTAssertEqual(Read.document(previous: "Title", sample: partial, invalidated: true), .unavailable)
        }
        XCTAssertEqual(Read.reconcile(text: .unchanged, pixels: nil, needsPixels: true), .unavailable)
        XCTAssertEqual(Read.reconcile(text: .changed, pixels: false, needsPixels: true), .changed)
        XCTAssertEqual(Read.reconcile(text: .unavailable, pixels: true, needsPixels: true), .changed)
    }

    func testVerifiedMethodRefreshEvictionAndRevocationAtCapacity() throws {
        var memory = VerifiedMethods()
        let bundle = "org.private.fixture"
        for i in 0..<8 {
            memory.record(bundle: bundle, kind: "ext\(i)", method: .shortcut, verified: true)
        }
        memory.record(bundle: bundle, kind: "EXT0", method: .menu, verified: true)
        memory.record(bundle: nil, kind: "ext1", method: .menu, verified: true)
        memory.record(bundle: "", kind: "ext1", method: .menu, verified: true)
        memory.record(bundle: bundle, kind: "", method: .menu, verified: true)
        memory.record(bundle: bundle, kind: "ext8", method: .menu, verified: false)
        for i in 0..<8 {
            XCTAssertNotNil(memory.hint(bundle: bundle, kind: "ext\(i)"))
        }
        memory.record(bundle: bundle, kind: "ext8", method: .menu, verified: true)
        XCTAssertNil(memory.hint(bundle: bundle, kind: "ext1"))
        let hint = try XCTUnwrap(memory.hint(bundle: bundle, kind: "ext0"))
        XCTAssertTrue(hint.contains("Save menu command"))
        XCTAssertFalse(hint.contains("Command+S"))
        XCTAssertFalse(hint.contains(bundle))
        XCTAssertFalse(hint.contains("ext0"))
        memory.record(bundle: bundle, kind: "Ext0", method: .menu, verified: false)
        XCTAssertNil(memory.hint(bundle: bundle, kind: "ext0"))
        for i in 2...8 {
            XCTAssertNotNil(memory.hint(bundle: bundle, kind: "ext\(i)"))
        }
    }
}
