import XCTest
@testable import GlideKit

final class WorkflowTests: XCTestCase {
    func testSteeringDuringDeliveryAndReturnFromAnotherApp() {
        var flow = GlideWorkflow()
        let copy = UUID(), other = UUID(), receipt = UUID(), value = Data([1])
        let first = flow.begin("Create a copy and add headings")
        XCTAssertTrue(flow.bindCopy(copy, for:first))
        let correction = flow.begin("Use the shorter title",correction:true)
        flow.record(first,receipt:receipt,target:copy,fingerprint:value,verified:false)
        flow.record(first,receipt:receipt,target:copy,fingerprint:value,verified:false)
        XCTAssertEqual(flow.effects.count,1)
        XCTAssertFalse(flow.bindCopy(other,for:first))
        XCTAssertEqual(flow.admission(first,target:copy,fingerprint:value,present:false),.stale)
        XCTAssertEqual(flow.admission(correction,target:copy,fingerprint:value,present:nil),.inspect)
        XCTAssertEqual(flow.admission(correction,target:other,fingerprint:value,present:true),.proceed)
        let next = flow.begin("Go back to the copy")
        XCTAssertEqual(flow.workingCopy,copy)
        XCTAssertFalse(flow.bindCopy(other,for:next))
        XCTAssertEqual(flow.admission(next,target:copy,fingerprint:value,present:true),.alreadyApplied)
        XCTAssertEqual(flow.admission(next,target:copy,fingerprint:value,present:false),.proceed)
        XCTAssertNil(GlideWorkflow().workingCopy)
    }
}
