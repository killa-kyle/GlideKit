import XCTest
@testable import GlideMac

final class BatchObservationPlanTests: XCTestCase {
    @MainActor private func decode(_ json: String) throws -> [MacAgentHost.UIAction] {
        try JSONDecoder().decode([MacAgentHost.UIAction].self, from: Data(json.utf8))
    }

    @MainActor func testOnlyTheLastClickBeforeTypingNeedsTheOldEditor() async throws {
        let actions = try decode(#"""
        [
            {"type":"click","x":1,"y":1},
            {"type":"click_label","label":"Field"},
            {"type":"wait","ms":25},
            {"type":"type","text":"alpha"},
            {"type":"click","x":2,"y":2},
            {"type":"wait","ms":25},
            {"type":"wait","ms":25},
            {"type":"type","text":"beta"},
            {"type":"click","x":3,"y":3}
        ]
        """#)
        let plan = BatchObservationPlan(actions)
        XCTAssertEqual(plan.laterClicks, [4, 8])
        XCTAssertEqual(plan.editorBeforeClick, [1, 4])
        XCTAssertFalse(actions.indices.contains { plan.checkEditor(at: $0, in: actions) })
    }

    @MainActor func testTypingChecksRespectWaitsAndRealInterveningActions() async throws {
        for (key, expected) in [("return", true), ("escape", false)] {
            let actions = try decode(#"""
            [
                {"type":"click","x":1,"y":1},
                {"type":"key","key":"\#(key)"},
                {"type":"wait","ms":25},
                {"type":"type","text":"entry"}
            ]
            """#)
            let plan = BatchObservationPlan(actions)
            XCTAssertTrue(plan.editorBeforeClick.isEmpty)
            XCTAssertTrue(plan.laterClicks.isEmpty)
            XCTAssertEqual(plan.checkEditor(at: 3, in: actions), expected)
        }
    }

    @MainActor func testRepeatedEntriesRetainOriginalBatchProtection() async throws {
        let actions = try decode(#"""
        [
            {"type":"type","text":"first"},
            {"type":"key","key":"tab"},
            {"type":"type","text":"second"},
            {"type":"wait","ms":25},
            {"type":"type","text":"third"}
        ]
        """#)
        let plan = BatchObservationPlan(actions)
        XCTAssertEqual(actions.indices.filter { plan.checkEditor(at: $0, in: actions) }, [2, 4])
    }

    @MainActor func testOnlyScrollMovementCanAdvanceReadback() async throws {
        let scroll = try decode(#"[{"type":"scroll","dy":20}]"#)
        let move = try decode(#"[{"type":"move","x":0,"y":0}]"#)
        XCTAssertTrue(BatchObservationPlan(move + scroll).canSettleEarly)
        XCTAssertFalse(BatchObservationPlan(move).canSettleEarly)
        for extra in try decode(#"[{"type":"wait","ms":100},{"type":"type","text":"x"},{"type":"key","key":"return"}]"#) {
            XCTAssertFalse(BatchObservationPlan(scroll + [extra] + move).canSettleEarly)
        }
    }

    func testOnlyDefiniteVisualChangeSkipsTextComparison() {
        typealias Read = MacAgentHost.Readback
        var scans = 0
        func scan() -> Read { scans += 1; return .changed }
        XCTAssertEqual(Read.reconcile(text: scan(), pixels: true, needsPixels: true), .changed)
        XCTAssertEqual(scans, 0)
        XCTAssertEqual(Read.reconcile(text: scan(), pixels: false, needsPixels: true), .changed)
        XCTAssertEqual(scans, 1)
        XCTAssertEqual(Read.reconcile(text: scan(), pixels: nil, needsPixels: true), .changed)
        XCTAssertEqual(scans, 2)
    }
}
