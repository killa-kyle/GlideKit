import XCTest
@testable import GlideCore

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

    @MainActor func testPureReadSurvivesFocusButDoesNotAuthorizeAnotherRequest() async throws {
        let link = try Link(instruction:"compare",targets:{["focus":$0,"left":"A","right":"B"]}) {_ in}
        defer {link.stop()}
        let source = try await link.deliver("first",captured:.now).0
        let result = try await link.infer(on:source,reading:["left","right"]) {
            try link.observe("second",captured:.now)
            XCTAssertFalse(Task.isCancelled)
            return "unchanged"
        }
        XCTAssertEqual(result,"unchanged")
        XCTAssertThrowsError(try link.requireDelivered(source))
        XCTAssertThrowsError(try link.requireEvidence(source,reading:["focus"]))
        do {
            _ = try await link.infer(on:source,reading:["left"]) {XCTFail("Started on stale frame")}
            XCTFail("Accepted obsolete start")
        } catch Link.Channel.Failure.changedFrame {}
    }

    @MainActor func testAllReadDependenciesMustRemainContinuous() async throws {
        let link = try Link(instruction:"compare",targets:{ value in
            value.isEmpty ? ["a":"stable"] : ["a":"stable","b":value]
        }) {_ in}
        defer {link.stop()}
        for update in ["changed",""] {
            let frame = try await link.deliver("original",captured:.now).0
            XCTAssertThrowsError(try link.requireEvidence(frame,reading:[]))
            XCTAssertThrowsError(try link.requireEvidence(frame,reading:["missing"]))
            do {
                _ = try await link.infer(on:frame,reading:["a","b"]) {
                    try link.observe(update,captured:.now)
                    XCTAssertTrue(Task.isCancelled)
                    try link.observe("original",captured:.now)
                    return "obsolete"
                }
                XCTFail("A restored target revived an old answer")
            } catch Link.Channel.Failure.changedFrame {}
        }
    }
}
