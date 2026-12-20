import XCTest
@testable import GlideKit

final class CompletionCheckTests: XCTestCase {
    func testRequiresReadbackForSameTarget() {
        var check = GlideCompletionCheck()
        check.record(.init(callID: "1", output: "", effect: .pending(target: "a", reason: "Still edited")))
        check.record(.init(callID: "2", output: "", effect: .verified(target: "b")))
        check.record(.init(callID: "3", output: "", interrupted: true, effect: .verified(target: "a")))
        XCTAssertEqual(check.concern(reply: "Saved"), "Still edited")
        check.record(.init(callID: "4", output: "", effect: .verified(target: "a")))
        XCTAssertNil(check.concern(reply: "Saved"))
        XCTAssertNotNil(check.concern(reply: ""))
    }
}
