import XCTest
import GlideHarness
import GlideToolLoop
@testable import GlideOpenAI

private actor Surface: GlideObservationSource {
    let tools = [try! GlideToolDefinition(name: "act", description: "", parameters: [:])]
    let updateID: String?
    let expired: Bool
    let retired: Bool
    let initialImage: Bool
    let updateImage: Bool
    var revisions = [String]()
    func sequence(_ values: [String]) { revisions = values }
    let delayed: Bool
    private(set) var actions = 0
    private(set) var checks = 0
    init(_ id: String?, delayed: Bool = false, initialImage: Bool = true, updateImage: Bool = true, expired: Bool = false, retired: Bool = false) {
        self.retired = retired
        self.expired = expired
        updateID = id
        self.delayed = delayed
        self.initialImage = initialImage
        self.updateImage = updateImage
    }
    func picture(_ label: String) -> GlideImageAttachment {
        try! .init(label: label, jpeg: Data([255,216,255,255,217]))
    }
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        actions += 1
        return .init(callID: call.id, output: "dispatched", images: initialImage ? [picture("before")] : [],
                     effect: .pending(target: "local", reason: "pending"))
    }
    func changedObservation(for ids: Set<String>, ticket: GlideInterruption.Ticket) async -> GlideToolResult? {
        checks += 1
        guard let updateID else { return nil }
        if delayed { try? await Task.sleep(for: .seconds(3)) }
        return .init(callID: updateID, output: revisions.isEmpty ? "updated" : revisions.removeFirst(), images: updateImage ? [picture("after")] : [], requiresReplan: expired, observationRetired: retired)
    }
}

private actor Reader: GlideReadbackProvider {
    nonisolated let acceptsIncrementalReadbacks: Bool
    init(append: Bool = false) { acceptsIncrementalReadbacks = append }
    private(set) var resets = 0
    private(set) var replay: [GlideTranscriptItem] = []
    private(set) var inputs: [[GlideTranscriptItem]] = []
    func resetConnection() async { resets += 1 }
    func stop() async {}
    func runTurn(instructions: String, tools: [GlideToolDefinition], transcript: [GlideTranscriptItem],
                 incremental: [GlideTranscriptItem], onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
                 onTextDelta: @escaping @Sendable (String) async -> Void,
                 onFirstToken: @escaping @Sendable () async -> Void) async throws -> GlideProviderTurn {
        replay = transcript
        inputs.append(incremental)
        if inputs.count == 1 {
            let call = GlideToolCall(id: "current", name: "act", arguments: Data("{}".utf8))
            await onToolCall(call)
            return .init(text: "", toolCalls: [call])
        }
        return .init(text: inputs.count == 2 ? "first" : "revised", toolCalls: [])
    }
}

final class ContinuityTests: XCTestCase {
    func testOnlyCurrentChangeReplacesStaleAnswerAndNeverReissuesInput() async {
        for id in [nil, "other", "current"] {
            let surface = Surface(id)
            let provider = Reader()
            let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                                            options: .init(instructions: "", modelOwnedCompletion: true))
            await runtime.submit("run")
            let inputs = await provider.inputs
            let actions = await surface.actions
            let checks = await surface.checks
            XCTAssertEqual(actions, 1)
            XCTAssertEqual(checks, id == "current" ? 2 : 1)
            XCTAssertEqual(inputs.count, id == "current" ? 3 : 2)
            let history = await runtime.transcript
            XCTAssertEqual(history.count, 4)
            guard case .assistant(let answer, _) = history.last else { return XCTFail() }
            XCTAssertEqual(answer, id == "current" ? "revised" : "first")
            if id == "current" {
                guard case .toolResult(let result) = inputs.last?.last else { return XCTFail() }
                XCTAssertEqual(result.images.map(\.label), ["after"])
                XCTAssertTrue(result.output.contains("dispatched"))
                XCTAssertTrue(result.output.contains("updated"))
                XCTAssertEqual(result.effects.count, 1)
            }
        }
    }

    func testStopDuringConfirmationDropsUpdate() async throws {
        let surface = Surface("current", delayed: true)
        let provider = Reader()
        let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                                        options: .init(instructions: "", modelOwnedCompletion: true))
        let run = Task { await runtime.submit("run") }
        for _ in 0..<100 where await surface.checks == 0 { try await Task.sleep(for: .milliseconds(10)) }
        await runtime.stop()
        await run.value
        let inputs = await provider.inputs
        let history = await runtime.transcript
        XCTAssertEqual(inputs.count, 2)
        guard case .toolResult(let result) = history.last else { return XCTFail() }
        XCTAssertEqual(result.images.map(\.label), ["before"])
    }
}

extension ContinuityTests {
    func testTextOnlyRefreshNeverWidensSharing() async {
        for offersImage in [false, true] {
            let surface = Surface("current", initialImage: false, updateImage: offersImage)
            let provider = Reader()
            let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                options: .init(instructions: "", modelOwnedCompletion: true))
            await runtime.submit("read")
            let inputs = await provider.inputs
            XCTAssertEqual(inputs.count, offersImage ? 2 : 3)
            guard case .toolResult(let result) = inputs.last?.last else { return XCTFail() }
            XCTAssertTrue(result.images.isEmpty)
            XCTAssertEqual(result.output.contains("updated"), !offersImage)
        }
    }
}

private actor PairedWindows: GlideObservationBatchSource {
    let tools = [try! GlideToolDefinition(name: "act", description: "", parameters: [:])]
    private(set) var actions: [String] = []
    let late: Bool
    let repeatUpdate: Bool
    var unsentReplan = false
    func invalidateUnsent() { unsentReplan = true }
    let delay: Bool
    private(set) var waiting = false
    private(set) var resumed = 0
    private var changesAgain = false
    func changeAfterSteering() { changesAgain = true }
    init(late: Bool, repeatUpdate: Bool = false, delay: Bool = false) {
        self.late = late
        self.repeatUpdate = repeatUpdate
        self.delay = delay
    }
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        actions.append(call.id)
        return .init(callID: call.id, output: "original " + call.id,
                     effect: .pending(target: call.id, reason: "pending"))
    }
    func changedObservations(for ids: Set<String>, confirming: Bool,
                             ticket: GlideInterruption.Ticket) async -> [GlideToolResult] {
        if delay && waiting && confirming && ids == ["A","B"] {
            resumed += 1
            if changesAgain && resumed == 2 { return [.init(callID: "B", output: "after steering")] }
            guard resumed == 1 else { return [] }
            return ["A","B"].map { .init(callID: $0, output: "live " + $0) }
        }
        guard ids == ["A","B"], confirming == late || repeatUpdate else { return [] }
        if delay {
            waiting = true
            try? await Task.sleep(for: .seconds(3))
        }
        if repeatUpdate {
            return [.init(callID: "A", output: confirming ? "newest" : "intermediate")]
        }
        return ["B","unknown","A","A"].map { .init(callID: $0, output: "updated " + $0, requiresReplan: unsentReplan && $0 == "B") }
    }
}

private actor PairReader: GlideSubmissionAwareProvider, GlideReadbackProvider {
    nonisolated let acceptsIncrementalReadbacks: Bool
    init(append: Bool = false) { acceptsIncrementalReadbacks = append }
    private(set) var resets = 0
    private(set) var replay: [GlideTranscriptItem] = []
    private(set) var submissions = [Bool]()
    func beginSubmission(steering: Bool) { submissions.append(steering) }
    private(set) var inputs: [[GlideTranscriptItem]] = []
    func resetConnection() async { resets += 1 }
    func stop() async {}
    func runTurn(instructions: String, tools: [GlideToolDefinition], transcript: [GlideTranscriptItem],
                 incremental: [GlideTranscriptItem], onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
                 onTextDelta: @escaping @Sendable (String) async -> Void,
                 onFirstToken: @escaping @Sendable () async -> Void) async throws -> GlideProviderTurn {
        replay = transcript
        inputs.append(incremental)
        if inputs.count <= 2 {
            let call = GlideToolCall(id: inputs.count == 1 ? "A" : "B", name: "act", arguments: Data("{}".utf8))
            await onToolCall(call)
            return .init(text: "", toolCalls: [call])
        }
        return .init(text: "result", toolCalls: [])
    }
}

extension ContinuityTests {
    func testSeparateBatchesReconcileTogetherWithNoRepeatedActions() async {
        for late in [false, true] {
            let provider = PairReader()
            let surface = PairedWindows(late: late)
            let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                                            options: .init(instructions: "", modelOwnedCompletion: true))
            await runtime.submit("compare")
            let actions = await surface.actions
            let inputs = await provider.inputs
            XCTAssertEqual(actions, ["A", "B"])
            XCTAssertEqual(inputs.count, late ? 4 : 3)
            let results = inputs.last?.compactMap { item -> GlideToolResult? in
                if case .toolResult(let r) = item { return r }
                return nil
            } ?? []
            XCTAssertEqual(results.map(\.callID), actions)
            for result in results {
                XCTAssertTrue(result.output.contains("original " + result.callID))
                XCTAssertEqual(result.output.components(separatedBy: "updated " + result.callID).count, 2)
                XCTAssertEqual(result.effects.count, 1)
            }
        }
    }
}

extension ContinuityTests {
    func testRepeatedUpdatesReplaceOnlyTheRefreshAndKeepTheReceipt() async {
        let provider = PairReader()
        let surface = PairedWindows(late: false, repeatUpdate: true)
        let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                                        options: .init(instructions: "", modelOwnedCompletion: true))
        await runtime.submit("compare")
        let history = await runtime.transcript
        let outputs = history.compactMap { item -> String? in
            guard case .toolResult(let r) = item else { return nil }
            return r.output
        }
        XCTAssertEqual(outputs.count, 2)
        XCTAssertTrue(outputs.first?.contains("original A") == true)
        XCTAssertTrue(outputs.first?.contains("newest") == true)
        XCTAssertFalse(outputs.first?.contains("intermediate") == true)
        XCTAssertEqual(outputs.last, "original B")
        let inputs = await provider.inputs
        XCTAssertEqual(inputs.count, 4)
    }

    func testSteeringRebindsBeforeAppendingLaterChanges() async throws {
        let provider = PairReader(append: true)
        let surface = PairedWindows(late: false, delay: true)
        await surface.changeAfterSteering()
        let runtime = GlideAgentRuntime(provider: provider, executor: surface,
            options: .init(instructions: "", modelOwnedCompletion: true))
        let task = Task { await runtime.submit("compare") }
        for _ in 0..<100 where await !surface.waiting { try await Task.sleep(for: .milliseconds(10)) }
        await runtime.submit("use the newer values")
        await task.value
        let inputs = await provider.inputs
        let actions = await surface.actions
        XCTAssertEqual(actions, ["A", "B"])
        guard inputs.count == 4, inputs[2].count > 2, inputs[3].count == 2,
              case .toolResult(let result) = inputs[3][1] else { return XCTFail() }
        XCTAssertTrue(result.output.hasSuffix("after steering"))
        XCTAssertTrue(result.callID.hasPrefix("refresh_"))
    }

    func testSteeringRefreshesBothWindowsBeforeNextInferenceWithoutReplayingInput() async throws {
        let provider = PairReader(append: true)
        let surface = PairedWindows(late: false, delay: true)
        let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                                        options: .init(instructions: "", modelOwnedCompletion: true))
        let task = Task { await runtime.submit("compare") }
        for _ in 0..<100 where await !surface.waiting { try await Task.sleep(for: .milliseconds(10)) }
        await runtime.submit("use the newer values")
        await task.value
        let inputs = await provider.inputs
        XCTAssertEqual(inputs.count, 3)
        let outputs = inputs.last?.compactMap { item -> String? in
            guard case .toolResult(let r) = item else { return nil }
            return r.output.components(separatedBy: "\n").last
        }
        XCTAssertEqual(outputs, ["live A", "live B"])
        let actions = await surface.actions
        XCTAssertEqual(actions, ["A", "B"])
        let count = await surface.resumed
        await runtime.submit("unrelated")
        let after = await surface.resumed
        XCTAssertEqual(count, after)
        let boundaries = await provider.submissions
        XCTAssertEqual(boundaries, [false, true, false])
    }

    func testProviderResetsEffortOnFreshSubmission() async {
        for override in [nil, "medium"] as [String?] {
            let provider = GlideResponsesProvider(config: .init(model: "test", reasoningEffort: "low",
                steeringEffort: override, tokenProvider: { "unused" }))
            await provider.beginSubmission(steering: true)
            let steering = await provider.submissionEffort
            XCTAssertEqual(steering, override ?? "low")
            await provider.beginSubmission(steering: false)
            let fresh = await provider.submissionEffort
            XCTAssertEqual(fresh, "low")
        }
    }

    func testCancellationDuringBatchRefreshKeepsBothReceipts() async throws {
        let provider = PairReader(append: true)
        let surface = PairedWindows(late: false, delay: true)
        let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                                        options: .init(instructions: "", modelOwnedCompletion: true))
        let task = Task { await runtime.submit("compare") }
        for _ in 0..<100 where await !surface.waiting { try await Task.sleep(for: .milliseconds(10)) }
        await runtime.stop()
        await task.value
        let history = await runtime.transcript
        let outputs = history.compactMap { item -> String? in
            guard case .toolResult(let r) = item else { return nil }
            return r.output
        }
        XCTAssertEqual(outputs, ["original A", "original B"])
        let inputs = await provider.inputs
        XCTAssertEqual(inputs.count, 2)
    }
}

extension ContinuityTests {
    func testSecondChangeSupersedesFirstWithoutRepeatingMutation() async {
        let surface = Surface("current")
        await surface.sequence(["one", "two", "two"])
        let provider = Reader()
        let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                                        options: .init(instructions: "", modelOwnedCompletion: true))
        await runtime.submit("run")
        let inputs = await provider.inputs
        let actions = await surface.actions
        XCTAssertEqual(actions, 1)
        XCTAssertEqual(inputs.count, 4)
        guard case .toolResult(let result) = inputs.last?.last else { return XCTFail() }
        XCTAssertTrue(result.output.hasSuffix("two"))
        XCTAssertFalse(result.output.contains("one"))
    }

    @MainActor func testIndependentReadOrderAndInterrupt() async throws {
        let signal = GlideInterruption()
        var finished: [Int] = []
        let result = try await GlideObservationGroup.read(count: 3, ticket: signal.ticket()) { i in
            if i == 0 { try await Task.sleep(for: .milliseconds(60)) }
            finished.append(i)
            return i
        }
        XCTAssertEqual(result, [0,1,2])
        XCTAssertEqual(finished.first, 1)
        do {
            _ = try await GlideObservationGroup.read(count: 2, ticket: signal.ticket()) { i in
                signal.interrupt()
                return i
            }
            XCTFail("Published an interrupted observation")
        } catch is CancellationError {}
    }
}

extension ContinuityTests {
    func testNeverPublishSupersededAnswerAtBudgetLimit() async {
        let surface = Surface("current")
        await surface.sequence(["first revision", "second revision"])
        let provider = Reader()
        let runtime = GlideAgentRuntime(provider: provider, executor: surface,
            options: .init(instructions: "", maxStepsPerTurn: 3, modelOwnedCompletion: true))
        await runtime.submit("run")
        let transcript = await runtime.transcript
        let actions = await surface.actions
        XCTAssertEqual(actions, 1)
        guard case .toolResult(let result) = transcript.last else { return XCTFail("Published stale answer") }
        XCTAssertTrue(result.output.hasSuffix("second revision"))
    }
}

extension ContinuityTests {
    func testTextDeltaRevisesOnlyTheChangedEvidenceAndKeepsCanonicalReplay() async throws {
        let source = Surface("current", initialImage: false, updateImage: false)
        await source.sequence(["one", "two", "two"])
        let provider = Reader(append: true)
        let runtime = GlideAgentRuntime(provider: provider, executor: source,
            options: .init(instructions: "", modelOwnedCompletion: true, incrementalObservations: true))
        await runtime.submit("run")
        let inputs = await provider.inputs
        let resets = await provider.resets
        let actions = await source.actions
        let history = await runtime.transcript
        let replay = await provider.replay
        XCTAssertEqual(resets, 0)
        XCTAssertEqual(actions, 1)
        XCTAssertEqual(inputs.count, 4)
        XCTAssertEqual(replay, Array(history.dropLast()))
        guard case .assistant(let final, _) = history.last,
              case .toolResult(let canonical) = replay.last else { return XCTFail() }
        XCTAssertEqual(final, "revised")
        XCTAssertTrue(canonical.output.contains("dispatched"))
        XCTAssertFalse(canonical.output.contains("one"))
        XCTAssertTrue(canonical.output.hasSuffix("two"))
        XCTAssertEqual(canonical.effects.count, 1)
        var ids = Set<String>()
        for (delta, revision) in zip(inputs.dropFirst(2), ["one", "two"]) {
            guard delta.count == 2, case .assistant("", let calls) = delta[0],
                  calls.count == 1, let read = calls.first, case .toolResult(let output) = delta[1]
                else { return XCTFail("Expected a local read and its paired output") }
            XCTAssertEqual(read.name, "observation_refresh")
            XCTAssertTrue(ids.insert(read.id).inserted)
            XCTAssertEqual(output.callID, read.id)
            XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: read.arguments),
                           ["source_call_id":"current"])
            XCTAssertTrue(output.output.hasSuffix(revision))
            XCTAssertFalse(output.output.contains("dispatched"))
            XCTAssertTrue(output.effects.isEmpty)
            XCTAssertTrue(output.images.isEmpty)
        }
    }

    func testUnsentReplanDoesNotForceReplayOfSyncedText() async {
        let provider = PairReader(append: true)
        let source = PairedWindows(late: false)
        await source.invalidateUnsent()
        let runtime = GlideAgentRuntime(provider: provider, executor: source,
            options: .init(instructions: "", modelOwnedCompletion: true))
        await runtime.submit("compare")
        let inputs = await provider.inputs
        let resets = await provider.resets
        let actions = await source.actions
        XCTAssertEqual(actions, ["A","B"])
        XCTAssertEqual(resets, 0)
        guard let tail = inputs.last, tail.count == 3, case .toolResult(let b) = tail[0],
              case .toolResult(let a) = tail[2] else { return XCTFail() }
        XCTAssertEqual(b.callID, "B")
        XCTAssertTrue(b.providerOutput.contains("plan=invalidated"))
        XCTAssertTrue(a.output.hasSuffix("updated A"))
    }

    func testDeltaAndUnsentReceiptDoNotDuplicateEachOther() async {
        let provider = PairReader(append: true)
        let source = PairedWindows(late: false)
        let runtime = GlideAgentRuntime(provider: provider, executor: source,
            options: .init(instructions: "", modelOwnedCompletion: true))
        await runtime.submit("compare")
        let inputs = await provider.inputs
        let actions = await source.actions
        let resets = await provider.resets
        XCTAssertEqual(actions, ["A","B"])
        XCTAssertEqual(resets, 0)
        guard let tail = inputs.last, tail.count == 3, case .toolResult(let b) = tail[0],
              case .assistant(_, let calls) = tail[1], case .toolResult(let a) = tail[2]
            else { return XCTFail("Expected B receipt followed by A readback") }
        XCTAssertEqual(b.callID, "B")
        XCTAssertTrue(b.output.hasSuffix("updated B"))
        XCTAssertEqual(a.callID, calls.first?.id)
        XCTAssertTrue(a.output.hasSuffix("updated A"))
    }

    func testRetiredTextInvalidatesAnswerWithoutReplayingActions() async throws {
        let source = Surface("current", initialImage: false, updateImage: false, expired: true, retired: true)
        let provider = Reader(append: true)
        let runtime = GlideAgentRuntime(provider: provider, executor: source,
            options: .init(instructions: "", modelOwnedCompletion: true))
        await runtime.submit(String(repeating: "Earlier task context. ", count: 1000))
        let inputs = await provider.inputs
        let resets = await provider.resets
        let actions = await source.actions
        XCTAssertEqual(actions, 1)
        XCTAssertEqual(resets, 0)
        guard let tail = inputs.last, tail.count == 2, case .toolResult(let r) = tail[1],
              case .assistant(_, let reads) = tail[0] else { return XCTFail() }
        XCTAssertEqual(reads.first?.name, "observation_refresh")
        XCTAssertEqual(reads.first?.id, r.callID)
        XCTAssertTrue(r.requiresReplan)
        XCTAssertTrue(r.output.contains("expired"))
        let canonical = await provider.replay
        guard case .toolResult(let original) = canonical.last else { return XCTFail() }
        XCTAssertEqual(original.callID, "current")
        XCTAssertTrue(original.output.contains("dispatched"))
        XCTAssertTrue(original.requiresReplan)
        func payload(_ items: [GlideTranscriptItem], _ previous: String?) throws -> String {
            try GlideResponsesProvider.buildCreateEvent(model: "fixture", reasoningEffort: nil,
                instructions: "verify", tools: source.tools, items: items, previousResponseID: previous)
        }
        let suffix = try payload(tail, "prior")
        let replay = try payload(canonical, nil)
        XCTAssertTrue(suffix.contains("plan=invalidated"))
        XCTAssertFalse(suffix.contains("Earlier task context"))
        XCTAssertTrue(replay.contains("Earlier task context"))
        XCTAssertTrue(replay.contains("plan=invalidated"))
        XCTAssertLessThan(suffix.utf8.count, replay.utf8.count / 10)
    }

    func testImagesExpiryAndDisabledDeltasRetainFullReplay() async {
        for (append, image, expired) in [(true,true,false),(true,false,true),(false,false,false)] {
            let source = Surface("current", initialImage: image, updateImage: image, expired: expired)
            let provider = Reader(append: append)
            let runtime = GlideAgentRuntime(provider: provider, executor: source,
                options: .init(instructions: "", modelOwnedCompletion: true))
            await runtime.submit("run")
            let inputs = await provider.inputs
            let replay = await provider.replay
            let resets = await provider.resets
            let actions = await source.actions
            XCTAssertEqual(resets, 1)
            XCTAssertEqual(inputs.last, replay)
            XCTAssertEqual(actions, 1)
        }
    }
}
