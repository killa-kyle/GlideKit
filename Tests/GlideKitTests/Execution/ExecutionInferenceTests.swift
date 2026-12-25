import XCTest
@testable import GlideCore

final class ExecutionInferenceTests:XCTestCase {
    @MainActor func testOnlyAcknowledgedReplacementReturns() async throws {
        let initial = UUID(), next = UUID()
        let (signal,writer) = AsyncStream<Void>.makeStream()
        let inference = GlideExecutionInference { report in
            report(.started(initial))
            for await _ in signal {break}
            report(.queued(initial))
            report(.retired(initial))
            report(.started(next))
            report(.completed(next))
            return next
        }
        let result = try await inference.verify { token in
            XCTAssertEqual(token,initial)
            writer.finish()
        }
        XCTAssertEqual(result,next)
        do {_ = try await inference.verify {_ in XCTFail()}; XCTFail()}
        catch GlideExecutionInference<UUID>.Failure.superseded {}
    }

    @MainActor func testProvisionalAndCrossedCompletionsAreInert() async throws {
        let first = UUID(), second = UUID()
        let cases:[[GlideResponseSteering.Event]] = [
            [.started(first),.completed(first)],
            [.started(first),.queued(first),.started(second),.completed(second)],
            [.started(first),.retired(first),.started(second),.completed(second)],
            [.started(first),.queued(first),.retired(first),.started(second),.completed(first)]
        ]
        for events in cases {
            let inference = GlideExecutionInference { report in events.forEach(report); return first }
            do {_ = try await inference.verify {_ in }; XCTFail()}
            catch GlideExecutionInference<UUID>.Failure.unconfirmed {}
        }
    }

    @MainActor func testCancellationClosesPendingVerification() async throws {
        let inference = GlideExecutionInference { report in
            report(.started(UUID()))
            try await Task.sleep(for:.seconds(60))
            return true
        }
        do {_ = try await inference.verify {_ in inference.cancel()}; XCTFail()}
        catch GlideExecutionInference<Bool>.Failure.unconfirmed {}
    }
}

extension ExecutionInferenceTests {
    @MainActor func testChangeDuringHandoffRetiresFirstReplacement() async throws {
        let initial = UUID(), next = UUID(), final = UUID()
        let (signal,writer) = AsyncStream<Void>.makeStream()
        let updates = GlideEvidenceStream<UUID>(refresh:{ token in
            XCTAssertEqual(token,next)
            writer.finish()
            return .sent
        })
        let inference = GlideExecutionInference { report in
            report(.started(initial))
            report(.queued(initial))
            report(.retired(initial))
            report(.started(next))
            for await _ in signal {break}
            report(.retired(next))
            report(.queued(next))
            report(.started(final))
            report(.completed(final))
            return final
        }
        let result = try await inference.verify(updates:updates) { _ in
            XCTAssertTrue(updates.changed())
        }
        XCTAssertEqual(result,final)
        XCTAssertEqual(updates.sent,1)
    }

    @MainActor func testCompletionCannotOvertakeAnUpload() async throws {
        let initial = UUID(), next = UUID()
        let updates = GlideEvidenceStream<UUID>(refresh:{ _ in .sent })
        let inference = GlideExecutionInference { report in
            report(.started(initial))
            report(.queued(initial))
            report(.retired(initial))
            report(.started(next))
            report(.completed(next))
            return next
        }
        do {
            _ = try await inference.verify(updates:updates) { _ in XCTAssertTrue(updates.changed()) }
            XCTFail()
        } catch GlideExecutionInference<UUID>.Failure.unconfirmed {}
    }
}
