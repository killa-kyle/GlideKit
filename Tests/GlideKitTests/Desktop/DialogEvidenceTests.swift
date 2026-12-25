import AppKit
import XCTest
@testable import GlideMac

final class DialogEvidenceTests: XCTestCase {
    @MainActor func testRejectedBatchCannotPoisonUnrelatedWindow() async throws {
        let host = MacAgentHost(includeImages: { false })
        host.modelOwnedCompletion = true
        host.evidence.observe(9)
        XCTAssertThrowsError(try host.checkSources([9, 12]))
        XCTAssertNoThrow(try host.checkSources([9]))
        XCTAssertThrowsError(try host.checkSources([12]))
        XCTAssertNoThrow(try host.checkSources([]))
        XCTAssertThrowsError(try host.checkSources([12]))
        host.evidence.observe(12)
        XCTAssertNoThrow(try host.checkSources([12]))
    }

    @MainActor func testSheetReadSatisfiesOnlyItsOwnSourceRequirement() async throws {
        let host = MacAgentHost(includeImages: { false })
        let element = AXUIElementCreateApplication(getpid())
        let parent = MacAgentHost.ResolvedWindow(app: .current, root: element, window: element,
                                                 windowID: 17, title: "Parent", bounds: .zero)
        // An ID in a title or in untrusted content cannot authorize an operation.
        let summary = "Dialog controls observed in window_id=42."
        host.recordContent(parent, text: summary, image: false)
        XCTAssertThrowsError(try host.checkSources([42]))
        host.recordContent(parent, text: summary, image: false, dialogID: 43)
        XCTAssertThrowsError(try host.checkSources([42]))
        host.recordContent(parent, text: summary, image: false, dialogID: 42)
        XCTAssertNoThrow(try host.checkSources([42]))
        XCTAssertThrowsError(try host.checkSources([17]))
    }
}
