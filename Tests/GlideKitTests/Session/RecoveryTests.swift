import XCTest
@testable import GlideCore

final class RecoveryTests: XCTestCase {
    func testChangingBlockersCannotResetAnUnresolvedFailure() {
        var state = GlideRecovery()
        let id = UUID()
        XCTAssertEqual(state.observe(target:id,cause:.focus,inputUnverified:true),.inspectEffect)
        XCTAssertEqual(state.observe(target:id,cause:.layout,inputUnverified:false),.replan)
        XCTAssertEqual(state.observe(target:id,cause:.focus,inputUnverified:false),.refocus)
        XCTAssertEqual(state.observe(target:UUID(),cause:.focus,inputUnverified:false),.refocus)
        XCTAssertEqual(state.observe(target:id,cause:.focus,inputUnverified:false),.pause)
        state.confirmedProgress()
        XCTAssertEqual(state.observe(target:id,cause:.focus,inputUnverified:false),.refocus)
    }
}
