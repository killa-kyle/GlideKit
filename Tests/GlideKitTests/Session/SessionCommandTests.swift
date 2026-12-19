import XCTest
import GlideKit

final class SessionCommandTests:XCTestCase {
    @MainActor func testControls() async throws {
        let records = ["hangup","canvas draft","canvas.list","confirm 900 3,4","confirm.cancel",
                       "task.activate 3","task.dismiss 3","task.finish 3"]
        let commands = try records.map {try GlideSessionCommand(record:$0)}
        XCTAssertEqual(commands.compactMap(\.commandKind),[.hangup,.canvas,.canvasList,.confirm,.cancelConfirmation,.activate,.dismiss,.finish])
        for record in ["task.finish 0","task.activate -1","confirm 1 nan,2","confirm.cancel extra","canvas","hangup\nclick","click"] {
            XCTAssertThrowsError(try GlideSessionCommand(record:record))
        }
        let review = GlidePendingReview()
        var outcomes = [GlidePendingReview.Outcome]()
        let first = try review.begin(milliseconds:1000) {outcomes.append($0)}
        let second = try review.begin(milliseconds:1000) {outcomes.append($0)}
        review.resolve(first,.acknowledged)
        XCTAssertEqual(review.id,second)
        review.resolve(second,.cancelled)
        XCTAssertEqual(outcomes,[.replaced,.cancelled])
        XCTAssertNil(review.id)
    }
}
