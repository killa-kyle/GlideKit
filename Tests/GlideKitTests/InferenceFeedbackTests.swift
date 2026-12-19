import XCTest
import GlideKit

final class InferenceFeedbackTests:XCTestCase {
    @MainActor func testEvidenceBelongsToExactRequest() async throws {
        let feedback = GlideInferenceFeedback {_,_ in}
        var samples = [GlideInferenceFeedback.EvidenceTiming]()
        feedback.onEvidence = {_,value in samples.append(value)}
        let now = ContinuousClock.now, scene = UUID()
        feedback.observe(scene:scene,at:now)
        let first = try feedback.begin(scene:scene)
        let captures = [now,now.advanced(by:.milliseconds(-70))]
        XCTAssertFalse(try feedback.bindEvidence(captures,for:first,invalidated:now))
        XCTAssertTrue(try feedback.bindEvidence(captures,for:first,invalidated:now.advanced(by:.milliseconds(-100))))
        XCTAssertFalse(try feedback.bindEvidence([now],for:first))
        try feedback.record(.sent,for:first,at:now.advanced(by:.milliseconds(20)))
        try feedback.record(.sent,for:first)
        let next = try feedback.begin(scene:scene)
        XCTAssertThrowsError(try feedback.bindEvidence([now],for:first))
        try feedback.record(.ready,for:next)
        XCTAssertFalse(try feedback.bindEvidence([now],for:next))
        XCTAssertEqual(samples.count,1)
        XCTAssertEqual(samples.first?.oldestAge,.milliseconds(90))
        XCTAssertEqual(samples.first?.spread,.milliseconds(70))
        XCTAssertEqual(samples.first?.sinceInvalidation,.milliseconds(120))
        XCTAssertEqual(samples.first?.count,2)
    }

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
        XCTAssertEqual(try feedback.latestAdvice(for:request),.obstruction)
        XCTAssertEqual(try feedback.finishReview(for:request),.obstruction)
        XCTAssertNil(try feedback.finishReview(for:request))
        let retry = try feedback.begin(scene:scene)
        XCTAssertNil(retry.advice)
        XCTAssertThrowsError(try feedback.latestAdvice(for:request))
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

extension InferenceFeedbackTests {
    func testSupersededCitation() throws {
        let change = try XCTUnwrap(GlideReadingChange(previous:"\u{200e}24,008,731",current:"240,087,318"))
        XCTAssertTrue(change.citesOnlyPrevious("The display reads 24,008,731."))
        XCTAssertFalse(change.citesOnlyPrevious("24,008,731 changed to 240,087,318."))
        XCTAssertFalse(change.citesOnlyPrevious("124,008,731"))
        XCTAssertFalse(change.citesOnlyPrevious("240,087,318"))
        XCTAssertNil(GlideReadingChange(previous:" Ready ",current:"Ready"))
    }
}
