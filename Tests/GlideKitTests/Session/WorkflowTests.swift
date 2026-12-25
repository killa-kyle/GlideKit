import XCTest
@testable import GlideCore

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

    func testScopedTransferSurvivesSteeringButNotFocusDriftOrRevocation() {
        var flow = GlideWorkflow()
        let source = UUID(), output = UUID(), unrelated = UUID()
        let first = flow.begin("Compare and prepare a draft")
        XCTAssertTrue(flow.bindAccess(.readOnly,target:source,for:first))
        XCTAssertTrue(flow.bindAccess(.writable,target:output,for:first))
        let next = flow.begin("Use the corrected figures",correction:true)
        XCTAssertFalse(flow.bindAccess(.writable,target:source,for:next))
        XCTAssertFalse(flow.bindAccess(.writable,target:unrelated,for:first))
        XCTAssertTrue(flow.permits(.inspect,for:next,target:source,liveTarget:source,focused:false,authorized:true))
        XCTAssertTrue(flow.permits(.navigate,for:next,target:source,liveTarget:source,focused:true,authorized:true))
        XCTAssertFalse(flow.permits(.mutate,for:next,target:source,liveTarget:source,focused:true,authorized:true))
        XCTAssertFalse(flow.permits(.mutate,for:first,target:output,liveTarget:output,focused:true,authorized:true))
        XCTAssertFalse(flow.permits(.mutate,for:next,target:output,liveTarget:source,focused:true,authorized:true))
        XCTAssertFalse(flow.permits(.mutate,for:next,target:output,liveTarget:output,focused:false,authorized:true))
        XCTAssertFalse(flow.permits(.mutate,for:next,target:unrelated,liveTarget:unrelated,focused:true,authorized:true))
        XCTAssertFalse(flow.permits(.mutate,for:next,target:output,liveTarget:output,focused:true,authorized:false))
        XCTAssertTrue(flow.permits(.mutate,for:next,target:output,liveTarget:output,focused:true,authorized:true))
        XCTAssertTrue(flow.bindAccess(.readOnly,target:output,for:next))
        XCTAssertFalse(flow.permits(.mutate,for:next,target:output,liveTarget:output,focused:true,authorized:true))
    }
}
