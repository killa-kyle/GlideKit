import XCTest
@testable import GlideCore

final class ReadPacingTests: XCTestCase {
    func testFailedFirstFrameCannotStarveTheNextCommand() {
        let start = ContinuousClock.now
        var gate = GlideReadPacing()
        var count = 0
        for tick in 0..<1000 {
            let now = start.advanced(by: .milliseconds(tick))
            if gate.ready(at: now) {
                count += 1
                gate.finish(published: false, at: now)
            }
        }
        XCTAssertEqual(count, 2)
        gate.reset()
        XCTAssertTrue(gate.ready(at: start))
        gate.finish(published: true, at: start)
        XCTAssertFalse(gate.ready(at: start.advanced(by: .milliseconds(119))))
        XCTAssertTrue(gate.ready(at: start.advanced(by: .milliseconds(120))))
    }
}
