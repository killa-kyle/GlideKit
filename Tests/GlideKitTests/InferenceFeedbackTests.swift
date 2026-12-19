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

extension InferenceFeedbackTests {
    @MainActor func testLateAndSupersededReviewsAreReportedOnce() async throws {
        let feedback = GlideInferenceFeedback { _,_ in }
        var statuses = [GlideInferenceFeedback.ReviewStatus]()
        feedback.onReview = { status,time in
            XCTAssertGreaterThanOrEqual(time,.zero)
            statuses.append(status)
        }
        let scene = UUID()
        feedback.observe(scene:scene)
        feedback.review(scene:scene,before:"",after:"") { _,_ in .wrongTarget }
        let source = try feedback.begin(scene:scene)
        XCTAssertNil(try feedback.finishReview(for:source))
        XCTAssertNil(try feedback.finishReview(for:source))
        feedback.observe(scene:scene)
        feedback.review(scene:scene,before:"",after:"") { _,_ in .obstruction }
        feedback.observe(scene:UUID())
        await Task.yield()
        XCTAssertEqual(statuses,[.late,.superseded])
    }

    @MainActor func testReviewFailureAndNoAdviceDifferFromSuccessfulAdvice() async throws {
        let feedback = GlideInferenceFeedback { _,_ in }
        var statuses = [GlideInferenceFeedback.ReviewStatus]()
        feedback.onReview = { status,_ in statuses.append(status) }
        for n in 0...2 {
            let scene = UUID()
            feedback.observe(scene:scene)
            feedback.review(scene:scene,before:"",after:"") { _,_ in
                if n == 0 {throw GlideInferenceFeedback.Failure.superseded}
                return n == 1 ? nil : .inspect
            }
            let source = try feedback.begin(scene:scene)
            let deadline = ContinuousClock.now.advanced(by:.seconds(1))
            while !feedback.reviewFinished && ContinuousClock.now < deadline {await Task.yield()}
            XCTAssertEqual(try feedback.finishReview(for:source),n == 2 ? .inspect : nil)
        }
        XCTAssertEqual(statuses,[.failed,.noAdvice,.advised])
    }
}
