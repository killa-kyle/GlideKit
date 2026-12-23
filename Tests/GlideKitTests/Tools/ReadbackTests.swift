import XCTest
@testable import GlideMCP

final class ReadbackTests:XCTestCase {
    @MainActor func testDeliverySurvivesLostReadback() async {
        let sent = GlideCommandResult(id:UUID(),completed:true,inputIssued:true,captureToReadyMS:nil,readyToStartMS:0,executionMS:1)
        let request = GlideRequest(targets:[.init(app:"Test",actions:"click Done")],includeState:true)
        for missing in [[Int](),[1]] {
            let result = GlideReceipt.afterReadbackLoss(commands:[sent],total:1,missingTargets:missing)!
            XCTAssertEqual(result.state,"sent")
            XCTAssertEqual(result.reason,missing.isEmpty ? "readback_unavailable" : "target_disappeared")
            XCTAssertEqual(result.commands?.first?.id,sent.id)
            XCTAssertNil(result.versions)
            XCTAssertFalse(GlideServer.mayAdvance(request,after:result))
        }
        XCTAssertTrue(GlideServer.mayAdvance(request,after:.init("sent","",completed:1,total:1)))
        for status in [GlideCommandResult.Status.interrupted,.failed,.skipped] {
            let other = GlideCommandResult(id:UUID(),status:status,inputIssued:false,captureToReadyMS:nil,readyToStartMS:0,executionMS:0)
            XCTAssertNil(GlideReceipt.afterReadbackLoss(commands:[sent,other],total:2,missingTargets:[1]))
        }
        XCTAssertNil(GlideReceipt.afterReadbackLoss(commands:[sent],total:2,missingTargets:[1]))
        XCTAssertNil(GlideReceipt.afterReadbackLoss(commands:[sent,sent],total:2,missingTargets:[1]))
    }
}
