import XCTest
import GlideKit

final class InferenceFeedbackTests:XCTestCase {
    @MainActor func testOnlyCurrentRequestCanReportOrExecute() async throws {
        var samples = [Duration]()
        let feedback = GlideInferenceFeedback {_,time in samples.append(time)}
        let first = UUID(), second = UUID(), now = ContinuousClock.now
        feedback.observe(scene:first,at:now)
        let old = try feedback.begin(scene:first)
        let retry = try feedback.begin(scene:first)
        XCTAssertThrowsError(try feedback.validate(old))
        try feedback.record(.sent,for:retry,at:now.advanced(by:.milliseconds(7)))
        try feedback.record(.sent,for:retry)
        feedback.observe(scene:second)
        XCTAssertThrowsError(try feedback.record(.ready,for:retry))
        XCTAssertThrowsError(try feedback.begin(scene:first))
        XCTAssertEqual(samples,[.milliseconds(7)])
    }

    @MainActor func testNewEvidenceDiscardsPendingAdvice() async throws {
        let feedback = GlideInferenceFeedback {_,_ in}
        let first = UUID(), second = UUID()
        feedback.observe(scene:first)
        feedback.review(scene:first,before:"a",after:"b") {_,_ in .wrongTarget}
        feedback.observe(scene:second)
        await Task.yield()
        let current = try feedback.begin(scene:second)
        XCTAssertNil(current.advice)
    }
}

extension InferenceFeedbackTests {
    @MainActor func testAdviceDuringRequestIsConsumedOnce() async throws {
        let feedback = GlideInferenceFeedback {_,_ in}
        let scene = UUID()
        feedback.observe(scene:scene)
        let (gate,send) = AsyncStream<Void>.makeStream()
        feedback.review(scene:scene,before:"before",after:"after") {_,_ in
            for await _ in gate {break}
            return .obstruction
        }
        let request = try feedback.begin(scene:scene)
        XCTAssertNil(request.advice)
        send.yield(())
        send.finish()
        let deadline = ContinuousClock.now.advanced(by:.seconds(1))
        while !feedback.reviewFinished && ContinuousClock.now < deadline {await Task.yield()}
        XCTAssertEqual(try feedback.finishReview(for:request),.obstruction)
        XCTAssertNil(try feedback.finishReview(for:request))
        let retry = try feedback.begin(scene:scene)
        XCTAssertNil(retry.advice)
        XCTAssertThrowsError(try feedback.finishReview(for:request))
    }
}
