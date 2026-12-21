import XCTest
import GlideHarness

final class ExecutionTests: XCTestCase {
    func testInterruptInvalidatesOnlyOldInput() throws {
        let control = GlideInterruption()
        let old = control.ticket()
        var deliveries = 0
        try old.post { deliveries += 1 }
        control.interrupt()
        XCTAssertThrowsError(try old.post { deliveries += 1 })
        try control.ticket().post { deliveries += 1 }
        XCTAssertEqual(deliveries, 2)
    }
}
