@testable import GlideHarness
@testable import GlideToolLoop
import XCTest
@testable import GlideCore

final class CompletionCheckTests: XCTestCase {
    func testConfirmedOriginalAndSeparateDelivery() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("second")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let original = root.appendingPathComponent("notes.txt")
        let other = folder.appendingPathComponent("notes.txt")
        let output = folder.appendingPathComponent("other.pdf")
        try Data([1]).write(to: original)
        try Data([1]).write(to: other)
        let grant = GlidePathGrant(create: [output])
        var ledger = GlideDocumentLedger()
        XCTAssertNil(ledger.identityEvidence(for: original, scope: grant))
        ledger.bindOriginal(original)
        XCTAssertTrue(ledger.identityEvidence(for: original, scope: grant)?.contains("other.pdf") == true)
        XCTAssertTrue(ledger.identityEvidence(for: other, scope: grant)?.contains("different file") == true)
        try Data([2]).write(to: original, options: .atomic)
        XCTAssertTrue(ledger.identityEvidence(for: original, scope: grant)?.contains("identity changed") == true)
        ledger.reset()
        XCTAssertNil(ledger.identityEvidence(for: other, scope: grant))
    }

    func testRequiresReadbackForSameTarget() {
        var check = GlideCompletionCheck()
        check.record(.init(callID: "1", output: "", effect: .pending(target: "a", reason: "Still edited")))
        check.record(.init(callID: "2", output: "", effect: .verified(target: "b")))
        check.record(.init(callID: "3", output: "", interrupted: true, effect: .verified(target: "a")))
        XCTAssertEqual(check.concern(reply: "Saved"), "Still edited")
        check.record(.init(callID: "4", output: "", effect: .verified(target: "a")))
        XCTAssertNil(check.concern(reply: "Saved"))
        XCTAssertNotNil(check.concern(reply: ""))
    }
}

extension CompletionCheckTests {
    func testDiscoveryIsNotReadingAndSteeringKeepsOriginalSafe() {
        var evidence = GlideTurnEvidence()
        let original = URL(fileURLWithPath: "/docs/report")
        evidence.protect(original)
        evidence.observe(5)
        evidence.require([5, 7, 7])
        XCTAssertEqual(evidence.missing, [7])
        evidence.observe(7)
        XCTAssertTrue(evidence.missing.isEmpty)
        evidence.restart(steering: true)
        evidence.require([5])
        XCTAssertEqual(evidence.missing, [5])
        XCTAssertTrue(evidence.isProtected(URL(fileURLWithPath: "/docs/x/../report")))
        XCTAssertFalse(evidence.isProtected(URL(fileURLWithPath: "/other/report")))
        evidence.restart(steering: false)
        XCTAssertFalse(evidence.isProtected(original))
    }
}

extension CompletionCheckTests {
    func testReadbackMeasuresActualContent() {
        let result = GlideTextReadback(editor: "a\r\n\nb\n", inserted: "a\n\nb\n", saved: "a\nb")
        XCTAssertEqual(result.lineCount, 3)
        XCTAssertTrue(result.matchesInsertion)
        XCTAssertEqual(result.matchesStorage, false)
        XCTAssertEqual(GlideTextReadback(editor: "", inserted: "").lineCount, 0)
        XCTAssertNil(GlideTextReadback(editor: "é", inserted: "é").matchesStorage)
    }

    func testBlockedInputSurvivesUnrelatedWorkAndCannotVerifySave() {
        var check = GlideCompletionCheck()
        check.record(.init(callID: "1", output: "", isError: true,
            effect: .pending(target: "w", reason: "check file"),
            recovery: .blocked(scope: "w", reason: "covered")))
        XCTAssertTrue(check.allowRepair())
        for result in [
            GlideToolResult(callID: "2", output: "observed"),
            .init(callID: "3", output: "", recovery: .resumed(scope: "other")),
            .init(callID: "4", output: "", interrupted: true, recovery: .resumed(scope: "w")),
            .init(callID: "5", output: "", isError: true, recovery: .resumed(scope: "w"))
        ] {
            check.record(result)
            XCTAssertEqual(check.concern(reply: "done"), "covered")
            XCTAssertFalse(check.allowRepair())
        }
        check.record(.init(callID: "6", output: "", recovery: .resumed(scope: "w")))
        XCTAssertEqual(check.concern(reply: "done"), "check file")
        XCTAssertTrue(check.allowRepair())
        check.record(.init(callID: "7", output: "", effect: .verified(target: "w")))
        XCTAssertNil(check.concern(reply: "done"))
    }

    func testRepairNeedsVerifiedProgress() {
        var check = GlideCompletionCheck()
        for id in ["a", "b"] {
            check.record(.init(callID: id, output: "", effect: .pending(target: id, reason: "pending")))
        }
        XCTAssertTrue(check.allowRepair())
        check.record(.init(callID: "3", output: "", interrupted: true, effect: .verified(target: "a")))
        XCTAssertFalse(check.allowRepair())
        check.record(.init(callID: "4", output: "", effect: .verified(target: "a")))
        XCTAssertTrue(check.allowRepair())
        XCTAssertFalse(check.allowRepair())
    }
}

private struct FailingInput: GlideToolExecutor {
    let tools: [GlideToolDefinition] = []
    let interrupted: Bool
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        .init(callID: call.id, output: "ran", isError: call.name == "write",
              interrupted: interrupted && call.name == "write")
    }
}

extension CompletionCheckTests {
    func testReadbackSurvivesFailedWriteButNotStop() async {
        for interrupted in [false, true] {
            let gate = GlideInterruption()
            let pipeline = GlideExecutionBatch(executor: FailingInput(interrupted: interrupted),
                readOnlyNames: ["read"], ticket: gate.ticket(), onEvent: { _ in })
            for (id, name) in ["write", "write", "read", "write"].enumerated() {
                await pipeline.enqueue(.init(id: String(id), name: name, arguments: Data()))
            }
            let results = await pipeline.finish()
            XCTAssertEqual(results.count, 4)
            XCTAssertEqual(results["0"]?.output, "ran")
            XCTAssertNotEqual(results["1"]?.output, "ran")
            XCTAssertEqual(results["2"]?.interrupted, interrupted)
            XCTAssertEqual(results["2"]?.output == "ran", !interrupted)
            XCTAssertNotEqual(results["3"]?.output, "ran")
        }
    }
}

extension CompletionCheckTests {
    func testListingCannotStandInForObservingTheNamedDocument() {
        var coverage = GlideSourceCoverage(goal: "Compare Release Notes.md with LICENSE.")
        let folder = URL(fileURLWithPath: "/source", isDirectory: true)
        coverage.recordListing(folder: folder, labels: ["Release Notes.md", "LICENSE", "Notes", "LIC", "../LICENSE"])
        coverage.recordObservation(document: URL(fileURLWithPath: "/other/LICENSE"))
        XCTAssertEqual(coverage.listedOnly, ["LICENSE", "Release Notes.md"])
        coverage.recordObservation(document: folder.appendingPathComponent("LICENSE"))
        coverage.recordListing(folder: folder, labels: ["LICENSE"])
        XCTAssertEqual(coverage.listedOnly, ["Release Notes.md"])
    }
}

extension CompletionCheckTests {
    func testStaleSourceWindowSurvivesUnrelatedObservations() {
        var evidence = GlideSourceCoverage(goal: "Compare Alpha.md and Beta.md")
        XCTAssertTrue(evidence.reconcile(window: 7, requested: "Alpha.md", live: "Alpha.md — Editor"))
        XCTAssertFalse(evidence.reconcile(window: 7, requested: "Beta.md", live: "Alpha.md — Editor"))
        evidence.observedTitle("Summary.txt")
        XCTAssertEqual(evidence.unresolvedTitles, ["Beta.md"])
        XCTAssertTrue(evidence.reconcile(window: 7, requested: "Beta.md", live: "Beta.md — Editor"))
        evidence.observedTitle("Beta.md — Editor")
        XCTAssertTrue(evidence.unresolvedTitles.isEmpty)
    }
}

extension CompletionCheckTests {
    func testOpenHandoffRequiresMatchingDocumentAndSurvivesOtherReads() {
        let folder = URL(fileURLWithPath: "/reports", isDirectory: true)
        let report = folder.appendingPathComponent("Review.md")
        let other = URL(fileURLWithPath: "/archive/Review.md")
        var coverage = GlideSourceCoverage(goal: "Read Review.md and draft a summary.")
        XCTAssertFalse(coverage.beginHandoff(folder: folder, document: other))
        XCTAssertFalse(coverage.beginHandoff(folder: folder, document: folder.appendingPathComponent("view.md")))
        XCTAssertTrue(coverage.unobservedHandoffs.isEmpty)
        XCTAssertTrue(coverage.beginHandoff(folder: folder, document: report))
        coverage.recordObservation(document: other)
        coverage.observedTitle("Review.md")
        XCTAssertEqual(coverage.unobservedHandoffs, ["Review.md"])
        coverage.recordObservation(document: report)
        XCTAssertTrue(coverage.unobservedHandoffs.isEmpty)
    }
}

extension CompletionCheckTests {
    func testFailedLookupSurvivesUnrelatedToolsUntilDocumentRead() {
        var evidence = GlideSourceCoverage(goal: "Compare North sheet and South sheet.")
        XCTAssertFalse(evidence.failedLookup(nil))
        XCTAssertFalse(evidence.failedLookup("Nort"))
        XCTAssertFalse(evidence.failedLookup("Speculative editor"))
        XCTAssertTrue(evidence.failedLookup("South sheet"))
        evidence.observedTitle("North sheet")
        XCTAssertEqual(evidence.unresolvedTitles, ["South sheet"])
        evidence.recordObservation(document: URL(fileURLWithPath: "/reports/South sheet"))
        XCTAssertTrue(evidence.unresolvedTitles.isEmpty)
    }
}

private struct ReplanningObserver: GlideToolExecutor {
    let tools: [GlideToolDefinition] = []
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        if call.name == "refresh" {
            try? await Task.sleep(for: .milliseconds(20))
            return .init(callID: call.id, output: "changed", requiresReplan: true)
        }
        return .init(callID: call.id, output: "ran")
    }
}

extension CompletionCheckTests {
    func testConcurrentObservationCanRetireQueuedWritesWithoutLosingIndependentReads() async {
        let gate = GlideInterruption()
        let pipeline = GlideExecutionBatch(executor: ReplanningObserver(),
            readOnlyNames: ["read", "refresh"], ticket: gate.ticket(), onEvent: { _ in })
        for (id, name) in ["write", "refresh", "write", "read", "write"].enumerated() {
            await pipeline.enqueue(.init(id: String(id), name: name, arguments: Data()))
        }
        let receipts = await pipeline.finish()
        XCTAssertEqual(receipts.count, 5)
        XCTAssertEqual(receipts["0"]?.output, "ran")
        XCTAssertEqual(receipts["1"]?.requiresReplan, true)
        XCTAssertEqual(receipts["2"]?.isError, true)
        XCTAssertEqual(receipts["3"]?.output, "ran")
        XCTAssertEqual(receipts["4"]?.isError, true)
        let next = GlideExecutionBatch(executor: ReplanningObserver(),
            readOnlyNames: [], ticket: gate.ticket(), onEvent: { _ in })
        await next.enqueue(.init(id: "5", name: "write", arguments: Data()))
        let replacement = await next.finish()
        XCTAssertEqual(replacement["5"]?.output, "ran")
    }
}

extension CompletionCheckTests {
    func testUncoveredTargetCannotEarnRepairButDoesNotCompleteSkippedInput() {
        var check = GlideCompletionCheck()
        check.record(.init(callID: "1", output: "", isError: true, recovery: .blocked(scope: "original", reason: "covered")))
        XCTAssertTrue(check.allowRepair())
        check.record(.init(callID: "2", output: "", recovery: .uncovered(scope: "other", reason: "irrelevant")))
        check.record(.init(callID: "3", output: "", interrupted: true, recovery: .uncovered(scope: "original", reason: "stopped")))
        XCTAssertEqual(check.concern(reply: "Done"), "covered")
        XCTAssertFalse(check.allowRepair())
        check.record(.init(callID: "4", output: "", recovery: .uncovered(scope: "original", reason: "pending")))
        XCTAssertEqual(check.concern(reply: "Done"), "pending")
        XCTAssertFalse(check.allowRepair())
        check.record(.init(callID: "5", output: "", recovery: .resumed(scope: "other")))
        XCTAssertEqual(check.concern(reply: "Done"), "pending")
        check.record(.init(callID: "6", output: "", recovery: .resumed(scope: "original")))
        XCTAssertNil(check.concern(reply: "Done"))
    }
}

extension CompletionCheckTests {
    func testIndependentHostOutcomesCanAdvanceBeyondTwoCorrections() {
        var check = GlideCompletionCheck()
        XCTAssertTrue(check.allowRepair(pending: ["source", "copy", "destination"]))
        XCTAssertFalse(check.allowRepair(pending: ["source", "copy", "destination"]))
        XCTAssertTrue(check.allowRepair(pending: ["copy", "destination"]))
        XCTAssertTrue(check.allowRepair(pending: ["destination"]))
        XCTAssertFalse(check.allowRepair(pending: ["source", "destination"]))
        XCTAssertFalse(check.allowRepair(pending: ["destination"]))
    }
}

extension CompletionCheckTests {
    func testPanelEdgeRoundingDoesNotAllowMovementOrResize() {
        let frame = CGRect(x: -800, y: 12, width: 480, height: 320)
        XCTAssertTrue(GlideWindowCapture.panelMatches(frame.offsetBy(dx: 1, dy: -2), frame))
        XCTAssertFalse(GlideWindowCapture.panelMatches(frame.offsetBy(dx: 3, dy: 0), frame))
        XCTAssertFalse(GlideWindowCapture.panelMatches(frame.insetBy(dx: 0, dy: 4), frame))
        XCTAssertFalse(GlideWindowCapture.panelMatches(nil, frame))
    }
}

extension CompletionCheckTests {
    func testEscalationRequiresLiveAlternativesAndProgress() {
        var gate = GlideRecoveryProgress<String>()
        let work: Set<String> = ["panel", "source"]
        XCTAssertFalse(gate.deferQuestion(authorized: false, alternatives: work))
        XCTAssertFalse(gate.deferQuestion(authorized: true, alternatives: []))
        XCTAssertTrue(gate.deferQuestion(authorized: true, alternatives: work))
        XCTAssertFalse(gate.deferQuestion(authorized: true, alternatives: work))
        XCTAssertTrue(gate.deferQuestion(authorized: true, alternatives: ["source"]))
        XCTAssertFalse(gate.deferQuestion(authorized: true, alternatives: ["source"]))
        XCTAssertFalse(gate.deferQuestion(authorized: true, alternatives: []))
    }
}

extension CompletionCheckTests {
    func testDeferredQuestionAllowsOnlyOneReadOnlyProbeTurn() async throws {
        let gate = GlideInterruption()
        let pipe = GlideExecutionBatch(executor: FailingInput(interrupted: false),
            readOnlyNames: ["read"], observationsOnly: true, ticket: gate.ticket(), onEvent: { _ in })
        for name in ["write", "read", "ask"] {
            await pipe.enqueue(.init(id: name, name: name, arguments: Data()))
        }
        let results = await pipe.finish()
        XCTAssertEqual(results["read"]?.output, "ran")
        XCTAssertNotEqual(results["write"]?.output, "ran")
        XCTAssertNotEqual(results["ask"]?.output, "ran")
        let read = try GlideToolDefinition(name: "read", description: "", parameters: [:], isReadOnly: true)
        let write = try GlideToolDefinition(name: "write", description: "", parameters: [:])
        let ask = GlideTranscriptItem.toolResult(.init(callID: "1", output: "", nextObservations: ["read"]))
        func choice(_ tools: [GlideToolDefinition], _ items: [GlideTranscriptItem]) throws -> String? {
            let json = try GlideResponsesProvider.buildCreateEvent(model: "test", reasoningEffort: nil,
                instructions: "", tools: tools, items: items, previousResponseID: nil,
                toolChoice: .legacy(tools: tools, items: items))
            return (try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["tool_choice"] as? String
        }
        XCTAssertEqual(try choice([read], [ask]), "required")
        XCTAssertEqual(try choice([read, write], [ask]), "auto")
        XCTAssertEqual(try choice([read], [ask, .user(text: "another turn", images: [])]), "auto")
    }
}

extension CompletionCheckTests {
    func testDeliveryRejectsUnexpectedSelectionAndWrongDestination() {
        let folder = URL(fileURLWithPath: "/delivery", isDirectory: true)
        let wanted = URL(fileURLWithPath: "/source/package.zip")
        let extra = URL(fileURLWithPath: "/source/document.md")
        let outputs: Set<URL> = [folder.appendingPathComponent("package.zip")]
        var evidence = GlideTurnEvidence()
        XCTAssertTrue(evidence.matchesDelivery(items: [wanted], folder: folder, destinations: outputs))
        XCTAssertFalse(evidence.matchesDelivery(items: [wanted, extra], folder: folder, destinations: outputs))
        XCTAssertFalse(evidence.matchesDelivery(items: [wanted, wanted], folder: folder, destinations: outputs))
        XCTAssertFalse(evidence.matchesDelivery(items: [extra], folder: folder, destinations: outputs))
        XCTAssertFalse(evidence.matchesDelivery(items: [wanted], folder: folder.appendingPathComponent("other"), destinations: outputs))
        evidence.protect(wanted)
        XCTAssertFalse(evidence.matchesDelivery(items: [wanted], folder: folder, destinations: outputs))
    }

    func testVerifiedAlternateRouteCanDischargeMultipleSupersededBarriersOnlyWhenSuccessful() {
        var check = GlideCompletionCheck()
        check.record(.init(callID: "1", output: "", isError: true, recovery: .blocked(scope: "finder:10", reason: "focus lost")))
        check.record(.init(callID: "2", output: "", isError: true, recovery: .blocked(scope: "finder:11", reason: "rename stalled")))
        check.record(.init(callID: "3", output: "", isError: true, recovery: .blocked(scope: "editor:20", reason: "editor blocked")))

        // Errored or interrupted results cannot discharge barriers.
        check.record(.init(callID: "4", output: "", isError: true, recoveries: [.resumed(scope: "finder:10"), .resumed(scope: "finder:11")]))
        XCTAssertEqual(check.concern(reply: "done"), "editor blocked")
        check.record(.init(callID: "5", output: "", interrupted: true, recoveries: [.resumed(scope: "finder:10"), .resumed(scope: "finder:11")]))
        XCTAssertEqual(check.concern(reply: "done"), "editor blocked")

        // Successful verified delivery discharges only the superseded Finder scopes.
        check.record(.init(callID: "6", output: "delivered", recoveries: [.resumed(scope: "finder:10"), .resumed(scope: "finder:11")]))
        XCTAssertEqual(check.concern(reply: "done"), "editor blocked")

        // Discharging the remaining editor scope clears all concerns.
        check.record(.init(callID: "7", output: "resumed", recovery: .resumed(scope: "editor:20")))
        XCTAssertNil(check.concern(reply: "done"))
    }

    func testProtectedOriginalDetectsDiskMutationAndDocumentLedgerCatchesSiblingDrift() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let delivery = base.appendingPathComponent("delivery")
        try FileManager.default.createDirectory(at: delivery, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let origImage = base.appendingPathComponent("Source.png")
        let copyImage = base.appendingPathComponent("Copy.png")
        try Data("original-pixels".utf8).write(to: origImage)
        try Data("original-pixels".utf8).write(to: copyImage)
        var evidence = GlideTurnEvidence()
        // Stamp at first observation BEFORE any mutation occurs.
        evidence.stampIfUnseen(origImage)
        // Mutating original BEFORE protect() must still be caught when protect() runs!
        try Data("mutated-before-duplicate".utf8).write(to: origImage)
        evidence.protect(origImage)
        XCTAssertEqual(evidence.modifiedProtectedOriginals(), [origImage.standardizedFileURL])

        // Restore original bytes and verify unchanged vs modified copy detection.
        try Data("original-pixels".utf8).write(to: origImage)
        XCTAssertTrue(evidence.modifiedProtectedOriginals().isEmpty)
        XCTAssertTrue(evidence.isUnchangedCopy(copyImage, of: origImage))
        try Data("rotated-pixels!".utf8).write(to: copyImage)
        XCTAssertFalse(evidence.isUnchangedCopy(copyImage, of: origImage))

        // Document ledger binds originals only from verified in-place saves or
        // explicit paths—never from merely observing a same-named decoy window.
        let origDoc = base.appendingPathComponent("Summary.txt")
        let decoyDoc = delivery.appendingPathComponent("Summary.txt")
        try Data("line1\nline2\nline3\nline4\nline5\n".utf8).write(to: origDoc)
        try Data("line1\nline2\n".utf8).write(to: decoyDoc)

        var ledger = GlideDocumentLedger()
        // Observing decoy does not bind it, so real file has no conflict.
        XCTAssertNil(ledger.originalConflict(for: origDoc))
        // Binding after verified in-place save locks identity to origDoc.
        ledger.bindOriginal(origDoc)
        XCTAssertNil(ledger.originalConflict(for: origDoc))
        XCTAssertEqual(ledger.originalConflict(for: decoyDoc), origDoc.standardizedFileURL)
        ledger.bindOriginal(decoyDoc)
        XCTAssertEqual(ledger.original(named: "Summary.txt")?.url, origDoc.standardizedFileURL)
        ledger.reset()
        XCTAssertNil(ledger.originalConflict(for: decoyDoc))
    }

    func testOutcomeAssessmentFailsClosedOnMissingOutputsAndUnsavedSavesWhileAllowingDrafts() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let dst = base.appendingPathComponent("delivery")
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let missingZip = dst.appendingPathComponent("Handoff.zip")
        let doc = base.appendingPathComponent("Notes.txt")
        try Data("hello".utf8).write(to: doc)

        // Missing explicitly requested ZIP with zero deliver_file calls must be incomplete.
        let zipGoal = "Make a ZIP and put it in \(dst.path) as Handoff.zip."
        let seeded = GlideFileDelivery.explicitMissingDestinations(in: zipGoal)
        XCTAssertEqual(seeded, [missingZip.standardizedFileURL])
        if case let .incomplete(reason, pending) = GlideOutcomeAssessment.evaluate(.init(goal: zipGoal, destinations: seeded)) {
            XCTAssertTrue(pending.contains("output:" + missingZip.standardizedFileURL.path))
            XCTAssertTrue(reason.contains("before retrying"))
            XCTAssertFalse(reason.contains("Do not duplicate"))
        } else {
            XCTFail("Expected incomplete for missing requested ZIP")
        }

        // Negated destination must not be seeded.
        let negatedGoal = "Read notes. Do not save Handoff.zip in \(dst.path)."
        XCTAssertTrue(GlideFileDelivery.explicitMissingDestinations(in: negatedGoal).isEmpty)

        // Type-without-save when goal asks to save must be incomplete.
        let saveGoal = "Write a summary into Notes.txt and save it."
        if case .incomplete = GlideOutcomeAssessment.evaluate(.init(goal: saveGoal, unsavedEdits: [doc])) {
            // expected
        } else {
            XCTFail("Expected incomplete for unsaved edit when save requested")
        }

        // Draft / intentional unsaved task remains supported.
        let draftGoal = "Draft a note in Notes.txt. Don't save it yet."
        XCTAssertEqual(GlideOutcomeAssessment.evaluate(.init(goal: draftGoal, unsavedEdits: [doc])), .complete)
        let scratchGoal = "Type a quick outline into Notes.txt."
        XCTAssertEqual(GlideOutcomeAssessment.evaluate(.init(goal: scratchGoal, unsavedEdits: [doc])), .complete)
    }
}

extension CompletionCheckTests {
    func testSecondRouteAndOnlyVerifiedProgressRefillsBudget() {
        var check = GlideCompletionCheck(repairsPerProgress: 2)
        XCTAssertTrue(check.allowRepair(pending: ["source", "output"]))
        XCTAssertTrue(check.allowRepair(pending: ["source", "output", "noise"]))
        XCTAssertFalse(check.allowRepair(pending: ["source", "output"]))
        XCTAssertTrue(check.allowRepair(pending: ["output"]))
        XCTAssertTrue(check.allowRepair(pending: ["output"]))
        XCTAssertFalse(check.allowRepair(pending: ["source", "output"]))
        XCTAssertFalse(check.allowRepair(pending: ["output"]))
    }
}

extension CompletionCheckTests {
    func testDispatchHistorySeparatesTargetsAndSameLengthInput() {
        var history = GlideDispatchHistory<Int>()
        history.record("menu", fingerprint: 1, in: 1)
        history.record("other", fingerprint: 1, in: 2)
        history.record("menu", fingerprint: 1, in: 1)
        history.record("type", fingerprint: 2, in: 1)
        history.record("type", fingerprint: 3, in: 1)
        XCTAssertEqual(history.summary(in: 1), "menu ×2 → type → type")
        XCTAssertEqual(history.summary(in: 2), "other")
        for _ in 0..<65 { history.record("click", fingerprint: 4, in: 1) }
        XCTAssertEqual(history.summary(in: 1), "click ×12")
        XCTAssertEqual(history.summary(in: 2), "")
    }
}
