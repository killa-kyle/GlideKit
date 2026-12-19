import XCTest
import GlideKit

final class WindowFocusTests:XCTestCase {
    func testOpenFirstAppliesOnlyBeforeObservation() {
        let initial = GlideDesktopPrompt.commandRules(initial:true)
        let followup = GlideDesktopPrompt.commandRules(initial:false)
        XCTAssertEqual(initial,GlideEngineCommand.instructions)
        XCTAssertTrue(initial.contains("open with empty steps first"))
        XCTAssertFalse(followup.contains("open with empty steps first"))
        XCTAssertTrue(followup.contains("focused bound window, choose act directly"))
        XCTAssertTrue(followup.contains("switch windows"))
    }

    func testFocusDoesNotConfusePassiveReadingAndActivation() {
        typealias Focus = GlideDesktopPrompt.WindowFocus
        XCTAssertTrue(Focus.focused.guidance.contains("already focused"))
        XCTAssertTrue(Focus.background.guidance.contains("Reading alone requires no activation"))
        XCTAssertTrue(Focus.unknown.guidance.contains("unconfirmed"))
    }
}
