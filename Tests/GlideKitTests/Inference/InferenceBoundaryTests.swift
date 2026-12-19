import XCTest
import GlideKit

final class InferenceBoundaryTests:XCTestCase {
    @MainActor func testCompletionRechecksPendingCompanionBeforeDispatch() async throws {
        let watch = GlideInferenceWatch()
        var checks = 0
        do {
            try await watch.run {
                watch.observe(changed:true,source:UUID(),after:.seconds(60)) {checks += 1;return true}
                watch.observe(changed:false) {XCTFail();return false}
            }
            XCTFail("Returned a decision for superseded evidence")
        } catch GlideInferenceWatch.Failure.superseded {}
        XCTAssertEqual(checks,1)
    }

    @MainActor func testTransientChangeAtCompletionKeepsDecision() async throws {
        let watch = GlideInferenceWatch()
        var checks = 0
        let value = try await watch.run {
            watch.observe(changed:true,after:.seconds(60)) {checks += 1;return false}
            return 42
        }
        XCTAssertEqual(value,42)
        XCTAssertEqual(checks,1)
    }

    @MainActor func testRefreshFinishingAfterProviderCanStillRetireDecision() async throws {
        let watch = GlideInferenceWatch()
        let (requests,signal) = AsyncStream<Void>.makeStream()
        let (results,done) = AsyncStream<Void>.makeStream()
        do {
            try await watch.run(quietAfter:.milliseconds(1),refresh:{
                signal.yield(())
                for await _ in results {break}
                watch.observe(changed:true,after:.seconds(60)) {true}
            }) {
                for await _ in requests {break}
                done.yield(())
            }
            XCTFail("Missed the last in-flight refresh")
        } catch GlideInferenceWatch.Failure.superseded {}
    }
}
