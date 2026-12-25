import XCTest
@testable import GlideMCP

final class MCPExecutionTests: XCTestCase {
    @MainActor func testInterruptPreservesIssuedReceiptAndRejectsOverlap() async {
        let execution = GlideMCPExecution()
        let entered = expectation(description: "native dispatch")
        var calls = 0
        let running = Task {
            await execution.run("glide_computer") {
                calls += 1
                entered.fulfill()
                try? await Task.sleep(for: .seconds(3))
                return .init("sent", "issued", completed: 1, total: 1)
            }
        }
        await fulfillment(of: [entered], timeout: 1)
        let overlap = await execution.run("glide_computer") {
            calls += 1
            return .init("sent", "unexpected")
        }
        XCTAssertEqual(overlap.state, "busy")
        let cancellation = ContinuousClock.now
        running.cancel()
        let receipt = await running.value
        XCTAssertLessThan(cancellation.duration(to: .now), .seconds(1))
        XCTAssertEqual(receipt.completed, 1)
        XCTAssertEqual(receipt.message, "issued")
        XCTAssertTrue(receipt.evidence.interrupted)
        XCTAssertTrue(receipt.evidence.effectUnverified)
        XCTAssertNil(receipt.evidence.attemptedPrefix)
        XCTAssertEqual(calls, 1)
        let next = await execution.run("glide_validate") { .init("ok", "new generation") }
        XCTAssertEqual(next.state, "ok")
    }
}

extension MCPExecutionTests {
    func testReviewEndDistinguishesTimeoutFromCloseAndPreservesPartialInput() throws {
        let empty = GlideReviewEnd.expired.receipt()
        XCTAssertEqual(empty.reason, "approval_timeout")
        XCTAssertNil(empty.observations)
        XCTAssertNil(empty.pictures)
        XCTAssertEqual(GlideReviewEnd.dismissed.receipt().reason, "user_dismissed")
        let action = GlideCommandResult(id: UUID(), completed: false, inputIssued: true,
                                        captureToReadyMS: nil, readyToStartMS: 0, executionMS: 1)
        let partial = GlideReviewEnd.expired.receipt(total: 2, commands: [action])
        XCTAssertEqual(partial.commands?.first?.id, action.id)
        XCTAssertEqual(partial.completed, 0)
        XCTAssertEqual(partial.total, 2)
        XCTAssertFalse(partial.message.contains("No input"))
    }
}

extension MCPExecutionTests {
    private func command(_ status: GlideCommandResult.Status, issued: Bool) -> GlideCommandResult {
        .init(id: UUID(), status: status, inputIssued: issued,
              captureToReadyMS: nil, readyToStartMS: 0, executionMS: 0)
    }

    @MainActor private func wireEvidence(_ receipt: GlideReceipt) throws -> GlideReceiptEvidence {
        let result = try XCTUnwrap(GlideServer.toolResult(receipt))
        let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        let blocks = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(blocks.first?["text"] as? String)
        let textObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary)
        XCTAssertEqual(textObject, structured as NSDictionary)
        let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(structured["evidence"]))
        let evidence = try JSONDecoder().decode(GlideReceiptEvidence.self, from: data)
        XCTAssertEqual(evidence, receipt.evidence)
        let legacy = try JSONDecoder().decode(GlideReceipt.self, from: Data(text.utf8))
        XCTAssertEqual(legacy.commands?.map(\.id), receipt.commands?.map(\.id))
        return evidence
    }

    @MainActor func testPartialReceiptProjectsAttemptedPrefixAndSkippedSuffix() throws {
        let first = command(.succeeded, issued: true)
        let second = command(.interrupted, issued: true)
        let third = command(.skipped, issued: false)
        let receipt = GlideReceipt("stopped", "Check current state", completed: 1, total: 3,
                                   commands: [first, second, third])
        let evidence = try wireEvidence(receipt)
        XCTAssertEqual(evidence.attemptedPrefix, [first.id, second.id])
        XCTAssertEqual(evidence.skippedSuffix, [third.id])
        XCTAssertEqual(evidence.inputIssued, [first.id, second.id])
        XCTAssertTrue(evidence.interrupted)
        XCTAssertTrue(evidence.dispatchUncertain)
        XCTAssertTrue(evidence.effectUnverified)
        XCTAssertTrue(evidence.requiresReplan)
        XCTAssertEqual(evidence.provenance, .unknown)
    }

    @MainActor func testNormalReceiptDistinguishesObservationFromVerification() throws {
        let action = command(.succeeded, issued: true)
        let observed = GlideReceipt("sent", "Fresh state", completed: 1, total: 1,
                                    commands: [action], observations: ["state"])
        let evidence = try wireEvidence(observed)
        XCTAssertEqual(evidence.attemptedPrefix, [action.id])
        XCTAssertEqual(evidence.skippedSuffix, [])
        XCTAssertFalse(evidence.interrupted)
        XCTAssertFalse(evidence.dispatchUncertain)
        XCTAssertTrue(evidence.effectUnverified)
        XCTAssertEqual(evidence.provenance, .observed)
        let verified = GlideReceipt("sent", "Verified", completed: 1, total: 1,
                                    commands: [action], effectVerified: true)
        let verification = try wireEvidence(verified)
        XCTAssertEqual(verification.provenance, .verified)
        XCTAssertFalse(verification.effectUnverified)
        XCTAssertFalse(GlideReceipt("valid", "Syntax only", total: 2).evidence.dispatchUncertain)
        let lost = try XCTUnwrap(GlideReceipt.afterReadbackLoss(commands: [action], total: 1, missingTargets: []))
        let readbackLoss = try wireEvidence(lost)
        XCTAssertEqual(readbackLoss.attemptedPrefix, [action.id])
        XCTAssertTrue(readbackLoss.effectUnverified)
        XCTAssertTrue(readbackLoss.requiresReplan)
        let projected = lost.toolResult(callID: "row", target: "sheet")
        XCTAssertTrue(projected.requiresReplan)
        XCTAssertEqual(projected.effects.count, 1)
        XCTAssertEqual(verified.toolResult(callID: "verify", target: "sheet").effects, [.verified(target: "sheet")])
        XCTAssertTrue(lost.toolResult(callID: "ambiguous").effects.isEmpty)
        XCTAssertEqual(readbackLoss.provenance, .unknown)
    }

    @MainActor func testCancelledBeforeDispatchDoesNotInventCommandHistory() throws {
        let receipt = GlideReceipt("stopped", "Cancelled before dispatch.",
                                   reason: "cancelled_before_dispatch", interrupted: true)
        let evidence = try wireEvidence(receipt)
        XCTAssertTrue(evidence.interrupted)
        XCTAssertTrue(evidence.skipped)
        XCTAssertNil(evidence.attemptedPrefix)
        XCTAssertNil(evidence.skippedSuffix)
        XCTAssertNil(evidence.inputIssued)
        XCTAssertFalse(evidence.dispatchUncertain)
        XCTAssertFalse(evidence.effectUnverified)
    }

    @MainActor func testIncompleteHistoryDoesNotInventSkippedSuffix() throws {
        let action = command(.failed, issued: true)
        let evidence = try wireEvidence(.init("stopped", "Check state", total: 2, commands: [action]))
        XCTAssertEqual(evidence.attemptedPrefix, [action.id])
        XCTAssertNil(evidence.skippedSuffix)
        XCTAssertTrue(evidence.dispatchUncertain)
    }
}
