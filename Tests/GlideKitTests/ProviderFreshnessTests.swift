import XCTest
@testable import GlideKit

final class ProviderFreshnessTests:XCTestCase {
    typealias Link = GlideProviderSession<String,String>

    @MainActor func testQueuedSupersededObservationDoesNotReachProvider() async throws {
        var received = [String]()
        let link = try Link(instruction:"read") { event in
            if case .observation(_,_,let value,_) = event {received.append(value)}
        }
        defer {link.stop()}
        for value in ["first","second","third"] {try link.observe(value,captured:.now)}
        let latest = try await link.deliver("last",captured:.now)
        XCTAssertEqual(received,["last"])
        XCTAssertEqual(link.deliveredFrame,latest.0)
    }

    @MainActor func testNewObservationFromFeedbackInvalidatesResumingPlanner() async throws {
        weak var handle:Link?
        let link = try Link(instruction:"read") { event in
            if case .observation(_,_,let value,_) = event, value == "old" {
                _ = try? handle?.observe("replacement",captured:.now)
            }
        }
        handle = link
        defer {link.stop()}
        do {
            _ = try await link.deliver("old",captured:.now)
            XCTFail("Planner received an obsolete observation")
        } catch Link.Channel.Failure.changedFrame {}
        let latest = try await link.deliver("verified",captured:.now)
        XCTAssertEqual(latest.1,"verified")
    }

    @MainActor func testReplacementDuringPublicationCannotStrandWaiter() async throws {
        let link = try Link(instruction:"read") {_ in}
        defer {link.stop()}
        let original = try await link.deliver("initial",captured:.now).0
        let update = try link.begin(on:original) { [weak link] generation,_,_ in
            generation.cancel()
            _ = try? link?.observe("replacement",captured:.now)
        }
        defer {update.cancel()}
        do {
            _ = try await link.deliver("old",captured:.now)
            XCTFail("Nested publication returned an obsolete sample")
        } catch Link.Channel.Failure.changedFrame {}
        XCTAssertThrowsError(try link.requireDelivered(original))
        let fresh = try await link.deliver("verified",captured:.now).0
        try link.requireDelivered(fresh)
        try link.observe("queued",captured:.now)
        XCTAssertThrowsError(try link.requireDelivered(fresh))
    }

    @MainActor func testChangedFrameCancelsWorkAndRejectsLateSuccess() async throws {
        let link = try Link(instruction:"read") {_ in}
        defer {link.stop()}
        let frame = try await link.deliver("old",captured:.now).0
        do {
            _ = try await link.infer(on:frame) {
                try link.observe("changed",captured:.now)
                XCTAssertTrue(Task.isCancelled)
                return "obsolete"
            }
            XCTFail("Accepted obsolete success")
        } catch Link.Channel.Failure.changedFrame {}
        let fresh = try await link.deliver("fresh",captured:.now).0
        let answer = try await link.infer(on:fresh) { "ready" }
        XCTAssertEqual(answer,"ready")
    }

    @MainActor func testSteeringCancelsProposalWithoutRetryingOldInstruction() async throws {
        let link = try Link(instruction:"read") {_ in}
        defer {link.stop()}
        let frame = try await link.deliver("before",captured:.now).0
        do {
            _ = try await link.infer(on:frame) {
                try link.steer("different instruction")
                XCTAssertTrue(Task.isCancelled)
                return "obsolete"
            }
            XCTFail("Accepted superseded instruction")
        } catch is CancellationError {}
    }
}
