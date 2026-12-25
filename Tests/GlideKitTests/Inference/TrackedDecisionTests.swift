import XCTest
@testable import GlideCore

final class TrackedDecisionTests:XCTestCase {
    func testTransientAndPersistentFocusChanges() {
        let now = ContinuousClock.now
        var filter = GlideSnapshotFilter("A",settle:.milliseconds(90))
        XCTAssertFalse(filter.changed("B",at:now))
        XCTAssertFalse(filter.changed("A",at:now.advanced(by:.milliseconds(60))))
        XCTAssertFalse(filter.changed("B",at:now.advanced(by:.milliseconds(100))))
        XCTAssertFalse(filter.changed("C",at:now.advanced(by:.milliseconds(185))))
        XCTAssertFalse(filter.changed("C",at:now.advanced(by:.milliseconds(200))))
        XCTAssertEqual(filter.submitted,"A")
        XCTAssertTrue(filter.changed("C",at:now.advanced(by:.milliseconds(275))))
        XCTAssertFalse(filter.changed("C",at:now.advanced(by:.milliseconds(400))))
        XCTAssertEqual(filter.submitted,"C")
    }

    func testImmediateUpdate() {
        var filter = GlideSnapshotFilter(1,settle:.zero)
        XCTAssertTrue(filter.changed(2,at:.now))
        XCTAssertTrue(filter.changed(1,at:.now))
        XCTAssertFalse(filter.changed(1,at:.now))
    }
}
