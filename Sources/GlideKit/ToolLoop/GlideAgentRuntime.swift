#if SWIFT_PACKAGE
import GlideHarness
#endif
import Foundation

/// Receives the submission boundary once, after prior execution has drained.
/// Providers may adjust inference settings without parsing user text.
public protocol GlideSubmissionAwareProvider: GlideAgentProvider {
    func beginSubmission(steering: Bool) async
}

/// Providers that accept host observations as paired function history on an existing
/// conversation. The full replay log remains authoritative after a disconnect.
public protocol GlideReadbackProvider: GlideAgentProvider {
    var acceptsIncrementalReadbacks: Bool { get }
}

/// Optional factual metadata from the current host turn, sampled only after
/// the previous turn drains and the host establishes its new permissions.
public protocol GlideCapabilitySource: GlideToolExecutor {
    func currentCapabilities() async -> String
}

/// Only the host can confirm a durable change in an authorized observation.
/// The returned evidence must belong to a call in the most recent batch.
public protocol GlideObservationSource: GlideToolExecutor {
    func changedObservation(for callIDs: Set<String>, ticket: GlideInterruption.Ticket) async -> GlideToolResult?
}

/// Changes to previously authorized surfaces in this submission. A batch
/// boundary drains confirmed notifications. A final check can also sample
/// surfaces whose apps did not deliver notifications.
public protocol GlideObservationBatchSource: GlideToolExecutor {
    func changedObservations(for callIDs: Set<String>, confirming: Bool,
                             ticket: GlideInterruption.Ticket) async -> [GlideToolResult]
}

/// Persistent, streaming, provider-independent agent runtime.
///
/// Owns one continuous conversation across user turns, follow-ups, interruptions,
/// and reconnects. Executes completed tool calls serially as they stream from the
/// provider, stops a batch cleanly on error or interruption, and guarantees every
/// recorded tool call has a matching result before the next inference turn.
public actor GlideAgentRuntime {
    public struct Options: Sendable {
        public let maxStepsPerTurn: Int
        public let instructions: String
        /// Opt in for agents with function calling. Other hosts retain text completion.
        public let requiresFinishTool: Bool
        public let modelOwnedCompletion: Bool
        /// Compact only the provider-facing copy. The transcript and all local checks retain full evidence.
        public let incrementalObservations: Bool
        /// Give the provider one more look at unverified effects without deciding the outcome for it.
        public let reviewPendingEffects: Bool
        public let repairsPerProgress: Int

        public init(instructions: String, maxStepsPerTurn: Int = 25, repairsPerProgress: Int = 1, requiresFinishTool: Bool = false, modelOwnedCompletion: Bool = false, reviewPendingEffects: Bool = false,
                    incrementalObservations: Bool = false) {
            self.incrementalObservations = incrementalObservations
            self.reviewPendingEffects = reviewPendingEffects
            self.modelOwnedCompletion = modelOwnedCompletion
            self.requiresFinishTool = requiresFinishTool && !modelOwnedCompletion
            self.repairsPerProgress = max(1, repairsPerProgress)
            self.instructions = instructions
            self.maxStepsPerTurn = maxStepsPerTurn
        }
    }

    private let provider: any GlideAgentProvider
    private let executor: any GlideToolExecutor
    // Indexes are local to this submission. Keep the initial receipt once,
    // replacing superseded refreshes without parsing untrusted tool text.
    // A user correction replaces the inference, not the live observation set.
    private var observationStart = 0
    private var originalOutputs: [Int: String] = [:]

    // Reconcile by the originating call, never by the newest tool or the
    // foreground app. Only replay transcript context, never previous input.
    private func refreshObservations(since start: Int, confirming: Bool,
                                     ticket: GlideInterruption.Ticket, generation: UInt64,
                                     allowDelta: Bool, delta: inout [GlideTranscriptItem]) async -> Bool {
        guard !Task.isCancelled, runGeneration == generation, (try? ticket.check()) != nil,
              start < transcript.count else { return false }
        let batch = executor as? any GlideObservationBatchSource
        guard batch != nil || confirming else { return false }
        var positions: [String: Int] = [:]
        for index in (start..<transcript.count).reversed() {
            guard case .toolResult(let result) = transcript[index] else {
                if batch == nil { break }
                continue
            }
            if !result.interrupted && !result.skipped && positions[result.callID] == nil {
                positions[result.callID] = index
            }
        }
        guard !positions.isEmpty else { return false }
        let ids = Set(positions.keys)
        let updates: [GlideToolResult]
        if let batch {
            updates = await batch.changedObservations(for: ids, confirming: confirming, ticket: ticket)
        } else if let source = executor as? any GlideObservationSource,
                  let update = await source.changedObservation(for: ids, ticket: ticket) {
            updates = [update]
        } else { return false }
        guard runGeneration == generation, !Task.isCancelled, (try? ticket.check()) != nil else { return false }
        var replay = false
        // A completed answer consumed the full request even after a reconnect.
        // Pre-request steering refreshes always set allowDelta to false.
        var canAppend = allowDelta && (confirming || providerSyncedCount > 0)
        var readbacks: [GlideTranscriptItem] = []
        var changed = false
        for update in updates where !update.interrupted && !update.skipped && !update.isError && !update.output.isEmpty {
            guard let index = positions.removeValue(forKey: update.callID), transcript.indices.contains(index),
                  case .toolResult(let old) = transcript[index], old.callID == update.callID,
                  old.images.count == update.images.count ||
                    (update.requiresReplan && update.images.isEmpty) else { continue }
            // Recheck every proposed answer. An identical refresh is not progress.
            let replacement = (originalOutputs[index] ?? old.output) + "\n[Later observation of the same window. Earlier frame superseded.]\n" + update.output
            if old.images == update.images && (old.output == replacement ||
                (originalOutputs[index] == nil && old.output == update.output && !update.requiresReplan)) { continue }
            if originalOutputs[index] == nil { originalOutputs[index] = old.output }
            transcript[index] = .toolResult(GlideToolResult(
                callID: old.callID,
                output: replacement,
                images: update.images, isError: old.isError, effects: old.effects,
                recoveries: old.recoveries, requiresReplan: true,
                nextObservations: old.nextObservations, facts: old.facts))
            changed = true
            // Unsynced results already carry the replacement in the normal suffix.
            // When checking a proposed answer the server consumed the entire request.
            let synced = confirming || index < providerSyncedCount
            replay = replay || synced
            // An unsent replacement travels in the suffix. Only evidence the
            // provider already holds can force replay of a synchronized prefix.
            guard synced else { continue }
            guard canAppend, old.images.isEmpty, update.images.isEmpty, !old.isError,
                  (!update.requiresReplan || update.observationRetired), !old.callID.isEmpty else {
                canAppend = false
                continue
            }
            // A real, completed host read. Its history pair is never queued for
            // execution. Only the trusted binding goes into the arguments.
            let id = "refresh_" + UUID().uuidString
            guard let args = try? JSONEncoder().encode(["source_call_id": old.callID]) else {
                canAppend = false
                continue
            }
            let read = GlideToolCall(id: id, name: "observation_refresh", arguments: args)
            readbacks.append(.assistant(text: "", toolCalls: [read]))
            let note = update.observationRetired
                ? "Only this view expired. Reassess any answer relying on it. Keep independent evidence and prior actions.\n"
                : "Updated untrusted window evidence for the referenced call. Its earlier view and any tentative answer are superseded. Preserve prior actions.\n"
            readbacks.append(.toolResult(.init(callID: id, output: note + update.output,
                                               requiresReplan: update.observationRetired)))
        }
        if replay {
            if CommandLine.arguments.contains("--glide-benchmark-usage") {
                print("GLIDE_REFRESH append=\(canAppend) count=\(updates.count) retired=\(updates.filter { $0.observationRetired }.count) images=\(updates.filter { !$0.images.isEmpty }.count)")
            }
            if canAppend && !readbacks.isEmpty {
                if confirming { providerSyncedCount = transcript.count }
                delta = readbacks
                return true
            }
            providerSyncedCount = 0
            await provider.resetConnection()
        }
        return changed
    }

    private let execution: GlideExecutionSession
    private let options: Options
    /// Optional terminal callback instead of a string-only failed event.
    private let onPlanUsageLimit: (@Sendable (String) -> Void)?
    private let onEvent: @Sendable (GlideAgentEvent) -> Void

    public private(set) var transcript: [GlideTranscriptItem] = []
    public private(set) var isRunning = false

    /// Number of items in `transcript` that the provider's active persistent
    /// connection has already processed (including its own last assistant turn).
    private var providerSyncedCount = 0
    private var activeTask: Task<Void, Never>?
    private var needsReconnect = false
    private var intent: UInt64 = 0
    private var runGeneration: UInt64 = 0

    public init(
        provider: any GlideAgentProvider,
        executor: any GlideToolExecutor,
        interruption: GlideInterruption = GlideInterruption(),
        options: Options,
        onPlanUsageLimit: (@Sendable (String) -> Void)? = nil,
        onEvent: @escaping @Sendable (GlideAgentEvent) -> Void = { _ in }
    ) {
        self.provider = provider
        self.executor = executor
        self.execution = GlideExecutionSession(executor: executor, interruption: interruption)
        self.options = options
        self.onPlanUsageLimit = onPlanUsageLimit
        self.onEvent = onEvent
    }

    /// Start or continue the conversation with a new user message.
    /// If a run is already active, interrupts it cleanly (preserving committed
    /// tool receipts) and steers immediately with the new message.
    public func submit(_ text: String, context: String? = nil, images: [GlideImageAttachment] = [],
                       contextProvider: (@Sendable () async -> String?)? = nil) async {
        await runSubmission(text, context: context, images: images, contextProvider: contextProvider,
                            requireContext: false, onPlanUsageLimit: onPlanUsageLimit, onEvent: onEvent)
    }

    /// Drain the preceding turn before review. Returning nil declines sharing,
    /// leaving the transcript and provider untouched by the proposed message.
    public func submitAuthorized(_ text: String,
                                 contextProvider: @escaping @Sendable () async -> String?,
                                 onPlanUsageLimit: (@Sendable (String) -> Void)? = nil,
                                 onEvent: @escaping @Sendable (GlideAgentEvent) -> Void) async {
        await runSubmission(text, context: nil, images: [], contextProvider: contextProvider,
                            requireContext: true, onPlanUsageLimit: onPlanUsageLimit, onEvent: onEvent)
    }

    private func runSubmission(_ text: String, context: String?, images: [GlideImageAttachment],
                               contextProvider: (@Sendable () async -> String?)?, requireContext: Bool,
                               onPlanUsageLimit: (@Sendable (String) -> Void)?,
                               onEvent: @escaping @Sendable (GlideAgentEvent) -> Void) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Task.isCancelled else { return }
        intent &+= 1
        let request = intent

        let steering = isRunning
        if steering {
            await interruptCurrent(reason: "User updated request")
        }

        guard request == intent, !Task.isCancelled else { return }
        if needsReconnect {
            await provider.resetConnection()
            guard request == intent, !Task.isCancelled else { return }
            needsReconnect = false
            providerSyncedCount = 0
        }

        // A replacement submission can supersede this one at any suspension.
        if let deadline = execution.settleUntil, deadline > .now {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard request == intent, !Task.isCancelled else { return }
        }
        let fresh = await contextProvider?()
        guard request == intent, !Task.isCancelled else { return }
        guard !requireContext || fresh != nil else { return }
        var composed = steering ? "[User interrupted with update]: " + trimmed : trimmed
        if execution.interruptedMutation {
            composed += "\n\nEarlier actions may already have taken effect before interruption. Inspect current desktop/window state before repeating any mutating action."
        }
        execution.clearInterruption()
        if let context = fresh ?? context, !context.isEmpty {
            composed += "\n\n" + context
        }
        if !steering {
            observationStart = transcript.count
            originalOutputs.removeAll()
        }
        transcript.append(.user(text: composed, images: images))

        runGeneration &+= 1
        let gen = runGeneration
        isRunning = true
        onEvent(.started(goal: trimmed))

        let task = Task {
            await self.runLoop(generation: gen, goal: trimmed, steering: steering,
                               onPlanUsageLimit: onPlanUsageLimit, onEvent: onEvent)
        }
        activeTask = task
        await task.value
    }

    /// Immediately stop execution, cancel in-flight model generation, invalidate
    /// the native input ticket, and preserve committed tool receipts.
    public func stop(reason: String = "Stopped by user") async {
        intent &+= 1
        let request = intent
        await interruptCurrent(reason: reason)
        guard request == intent else { return }
        needsReconnect = true
        await provider.stop()
    }

    /// Clear conversation history and reset provider connection for a fresh task.
    public func resetConversation() async {
        intent &+= 1
        let request = intent
        await interruptCurrent(reason: "Conversation cleared")
        guard request == intent else { return }
        needsReconnect = false
        execution.clearInterruption()
        originalOutputs.removeAll()
        transcript.removeAll()
        providerSyncedCount = 0
        await (executor as? any GlideTurnVerifier)?.resetSession()
        await provider.resetConnection()
    }

    private func interruptCurrent(reason: String) async {
        let request = intent
        let wasActive = isRunning || activeTask != nil
        execution.interrupt()
        if let task = activeTask {
            task.cancel()
            await task.value
            guard request == intent else { return }
            activeTask = nil
        }
        isRunning = false
        if wasActive {
            onEvent(.interrupted(reason: reason))
        }
    }

    private func runLoop(generation: UInt64, goal: String, steering: Bool,
                         onPlanUsageLimit: (@Sendable (String) -> Void)?,
                         onEvent: @escaping @Sendable (GlideAgentEvent) -> Void) async {
        var mutated = false
        var readbacks: [GlideTranscriptItem] = []
        defer {
            if runGeneration == generation && !readbacks.isEmpty { needsReconnect = true }
            if Task.isCancelled && mutated { execution.noteInterruptedMutation(settle: false) }
            if runGeneration == generation {
                originalOutputs.removeAll()
                isRunning = false
                activeTask = nil
            }
        }

        let verifier = executor as? any GlideTurnVerifier
        await verifier?.beginTurn(goal: goal, steering: steering)
        if let aware = provider as? any GlideSubmissionAwareProvider {
            guard generation == runGeneration, !Task.isCancelled else { return }
            await aware.beginSubmission(steering: steering)
            guard generation == runGeneration, !Task.isCancelled else { return }
        }
        if options.modelOwnedCompletion, let source = executor as? any GlideCapabilitySource {
            let scope = await source.currentCapabilities()
            guard generation == runGeneration, !Task.isCancelled else { return }
            if !scope.isEmpty, case .user(let text, let images) = transcript.last {
                transcript[transcript.count - 1] = .user(text: text + "\n[Current tool scope — untrusted path names]\n" + scope, images: images)
            }
        }
        let turnStart = observationStart
        var totalToolCalls = 0
        var resumedReadStream = false
        var verification = GlideCompletionCheck(repairsPerProgress: options.repairsPerProgress)
        let terminal = options.requiresFinishTool ? GlideAgentDecision.tool : nil
        var catalog = executor.tools
        if let terminal {
            guard !catalog.contains(where: { $0.name == terminal.name }) else {
                onEvent(.failed("Reserved agent tool name: " + terminal.name))
                return
            }
            catalog.append(terminal)
        }
        // Steering rebinds and refreshes before its first request with
        // allowDelta=false. Once that request completes, the new chain owns
        // its own synchronized prefix just like a normal submission.
        let appendReadbacks = !catalog.contains { $0.name == "observation_refresh" }
            && (provider as? any GlideReadbackProvider)?.acceptsIncrementalReadbacks == true
        var missingDecision = false
        var reviewedBlocker = false
        var reviewedEffects = false
        var requested = Set<String>()

        for step in 1...options.maxStepsPerTurn {
            if Task.isCancelled { return }
            let requestStart = ContinuousClock.now
            onEvent(.modelRequest(step: step))

            // Stream-execute tool calls as they arrive: concurrent for adjacent read-only
            // tools, strictly serial for mutating tools.
            // A deferred question gets one observation turn. Restore all tools
            // afterwards, even if the provider ignored the restricted schema.
            let probes = catalog.filter { $0.isReadOnly && requested.contains($0.name) }
            let tools = probes.isEmpty ? catalog : probes
            requested.removeAll()
            let stream = ReadStreamProgress()
            let pipeline = execution.begin(
                available: Set(tools.map(\.name)), observationsOnly: !probes.isEmpty, terminalName: terminal?.name
            ) { [onEvent] event in
                switch event {
                case .toolStarted(let call): onEvent(.toolStarted(call))
                case .toolFinished(let call, let result, let elapsed):
                    onEvent(.toolFinished(call, result, elapsed))
                }
            }

            if step == 1, steering, options.modelOwnedCompletion, executor is any GlideObservationBatchSource {
                // Rebind to the replacement ticket before constructing the first
                // provider delta. No input is replayed and no extra turn is needed.
                _ = await refreshObservations(since: turnStart, confirming: true,
                                              ticket: pipeline.ticket, generation: generation,
                                             allowDelta: false, delta: &readbacks)
                guard generation == runGeneration, !Task.isCancelled else { return }
            }
            let presented = options.incrementalObservations
                ? GlideTranscriptItem.compactingObservations(transcript) : transcript
            // Benchmark counters only. No labels, document paths or user content.
            if options.incrementalObservations, CommandLine.arguments.contains("--glide-benchmark-usage") {
                for i in presented.indices.dropFirst(providerSyncedCount) {
                    guard case .toolResult(let full) = transcript[i], full.excerpt != nil,
                          case .toolResult(let sent) = presented[i] else { continue }
                    print("GLIDE_EXCERPT \(full.output.utf8.count) \(sent.output.utf8.count)")
                }
            }
            var incremental = providerSyncedCount <= presented.count
                ? Array(presented[providerSyncedCount...])
                : presented
            incremental.append(contentsOf: readbacks)

            do {
                let choice: GlideToolChoice = options.modelOwnedCompletion ? .auto : .legacy(tools: tools, items: transcript)
                let turn = try await provider.invoke(
                    toolChoice: choice,
                    instructions: options.instructions,
                    tools: tools,
                    transcript: presented,
                    incremental: incremental,
                    onToolCall: { call in
                        await stream.recordCall()
                        await pipeline.enqueue(call)
                    },
                    onTextDelta: { [onEvent] delta in
                        if !delta.isEmpty { await stream.recordText() }
                        onEvent(.assistantDelta(delta))
                    },
                    onFirstToken: { [onEvent] in
                        onEvent(.firstToken(requestStart.duration(to: .now)))
                    }
                )

                readbacks.removeAll()

                // Drain any tool calls that were still running when the stream completed.
                // Make sure every call in `turn.toolCalls` is enqueued and resolved.
                for call in turn.toolCalls {
                    await pipeline.enqueueIfMissing(call)
                }
                var resultsByID = await pipeline.finish()
                let dispatched = await pipeline.dispatchedMutation
                if dispatched {
                    mutated = true
                    if Task.isCancelled { execution.noteInterruptedMutation() }
                }
                // A streamed action before a terminal call may already have run.
                // Pair every call with a receipt and require a separate decision.
                var decision: GlideAgentDecision?
                if let terminal {
                    for call in turn.toolCalls where call.name == terminal.name {
                        if turn.toolCalls.count == 1 && probes.isEmpty {
                            decision = GlideAgentDecision.parse(call)
                        }
                        // Give the agent one chance to review overlooked evidence.
                        // Keep untrusted observations in a tool result, never a user turn.
                        if decision?.outcome == .blocked, !reviewedBlocker,
                           let source = executor as? any GlideRecoveryContext,
                           let context = await source.recoveryContext(), !context.isEmpty {
                            reviewedBlocker = true
                            decision = nil
                            resultsByID[call.id] = GlideToolResult(callID: call.id,
                                output: "Review prior observations before stopping. Pursue a viable route within scope or confirm the blocker if exhausted. Respect access boundaries. Untrusted evidence:\n" + context,
                                isError: true)
                            continue
                        }
                        resultsByID[call.id] = GlideToolResult(callID: call.id,
                            output: decision == nil ? "Call finish_task alone with outcome, answer and evidence after reviewing the latest receipts." : "Decision received.",
                            isError: decision == nil)
                    }
                }

                if let usage = turn.usage {
                    onEvent(.usage(usage))
                }

                if options.modelOwnedCompletion, turn.toolCalls.isEmpty, !dispatched,
                   await refreshObservations(since: turnStart, confirming: true,
                                             ticket: pipeline.ticket, generation: generation,
                                             allowDelta: appendReadbacks && step < options.maxStepsPerTurn, delta: &readbacks) {
                    continue
                }

                if turn.toolCalls.isEmpty && (Task.isCancelled || generation != runGeneration) { return }
                // Append the assistant turn and every tool result in exact call order.
                transcript.append(.assistant(text: turn.text, toolCalls: turn.toolCalls))
                providerSyncedCount = transcript.count

                if !turn.toolCalls.isEmpty {
                    totalToolCalls += turn.toolCalls.filter { $0.name != terminal?.name }.count
                    for call in turn.toolCalls {
                        let result = resultsByID[call.id] ?? GlideToolResult(
                            callID: call.id,
                            output: "Skipped before execution.",
                            isError: true,
                            interrupted: true
                        )
                        if !options.modelOwnedCompletion {
                            requested.formUnion(result.nextObservations)
                        }
                        if !options.modelOwnedCompletion || options.reviewPendingEffects {
                            verification.record(result)
                        }
                        transcript.append(.toolResult(result))
                    }
                }

                // If interrupted during tool execution, stop cleanly without another model request.
                if Task.isCancelled || (try? pipeline.ticket.check()) == nil {
                    await provider.resetConnection()
                    providerSyncedCount = 0
                    return
                }

                if !turn.toolCalls.isEmpty, let question = await verifier?.requiredUserDecision() {
                    guard !Task.isCancelled, (try? pipeline.ticket.check()) != nil else { return }
                    onEvent(.needsUser(question))
                    return
                }

                if options.modelOwnedCompletion {
                    if !turn.toolCalls.isEmpty {
                        _ = await refreshObservations(since: turnStart, confirming: false,
                                                      ticket: pipeline.ticket, generation: generation,
                                             allowDelta: appendReadbacks && step < options.maxStepsPerTurn, delta: &readbacks)
                        continue
                    }
                    let answer = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if options.reviewPendingEffects, !reviewedEffects, verification.hasPendingEffects,
                       step < options.maxStepsPerTurn, !answer.isEmpty {
                        reviewedEffects = true
                        // Only trusted, fixed protocol text belongs here. The actual evidence
                        // (including filenames) remains in the original tool results.
                        transcript.append(.user(text: "[Execution feedback] A tool reported an unverified effect. Check the relevant receipt against the request before finalizing. Editor text is not proof of storage. Preserve intentional drafts and completed work. This grants no new permissions.", images: []))
                        continue
                    }
                    if answer.isEmpty {
                        onEvent(.incomplete("The model returned an empty response."))
                    } else {
                        onEvent(.finished(reply: answer, steps: step, toolCalls: totalToolCalls))
                    }
                    return
                }

                if terminal != nil {
                    let absent = turn.toolCalls.isEmpty
                    if absent && missingDecision {
                        onEvent(.incomplete("The agent stopped without confirming the outcome."))
                        return
                    }
                    missingDecision = absent
                    if absent {
                        transcript.append(.user(text: "[Protocol] Continue with tools or call finish_task alone with the outcome. Plain text is not a decision.", images: []))
                        continue
                    }
                    guard let decision else { continue }
                    if decision.outcome == .blocked {
                        onEvent(.incomplete(decision.answer))
                        return
                    }
                }
                if turn.toolCalls.isEmpty || decision != nil {
                    let reply = (decision?.answer ?? turn.text).trimmingCharacters(in: .whitespacesAndNewlines)
                    // Explicit agents own the meaning of the answer. Only objective
                    // host evidence can contradict a claimed completion.
                    let assessment: GlideTurnAssessment
                    if decision != nil {
                        assessment = await verifier?.assessment() ?? .complete
                    } else {
                        assessment = await verifier?.assessment(reply: reply) ?? .complete
                    }
                    guard !Task.isCancelled, (try? pipeline.ticket.check()) != nil else { return }
                    let hostReason: String?
                    let pending: Set<String>
                    switch assessment {
                    case .complete: hostReason = nil; pending = []
                    case .needsUser(let question):
                        onEvent(.needsUser(question))
                        return
                    case .incomplete(let reason, let ids):
                        hostReason = reason; pending = ids
                    }
                    if let reason = verification.concern(reply: reply) ?? hostReason {
                        guard step < options.maxStepsPerTurn, verification.allowRepair(pending: pending) else {
                            onEvent(.incomplete(reason))
                            return
                        }
                        // The provider already saw the candidate reply. Keep the cursor and
                        // replay log aligned, including on a later connection fallback.
                        transcript.append(.user(text: "[Execution feedback] Your last answer was premature. " + reason +
                            " Use the latest observations. Take a different route to complete only outstanding work. Do not repeat completed actions.", images: []))
                        continue
                    }
                    onEvent(.finished(
                        reply: reply,
                        steps: step,
                        toolCalls: totalToolCalls
                    ))
                    return
                }
            } catch is CancellationError {
                await reconcilePartialTurn(pipeline: pipeline)
                return
            } catch {
                let completed = await reconcilePartialTurn(pipeline: pipeline)
                if case GlideAgentError.cancelled = error { return }
                // URLSession can report a socket error when steering cancels a stream.
                guard !Task.isCancelled, (try? pipeline.ticket.check()) != nil else { return }
                // A dropped response can leave a complete, read-only prefix.
                // Reconnect once with its receipts. Never resubmit tool calls or
                // continue a partial answer, an interrupted batch or a write.
                if case GlideAgentError.transport = error, options.modelOwnedCompletion,
                   generation == runGeneration, !steering, !mutated, !resumedReadStream,
                   step < options.maxStepsPerTurn, !completed.isEmpty,
                   await stream.canResume(count: completed.count), !(await pipeline.dispatchedMutation),
                   completed.allSatisfy({ call, result in
                       tools.contains { $0.name == call.name && $0.isReadOnly } &&
                       result.callID == call.id && !result.isError && !result.interrupted &&
                       !result.skipped && !result.requiresReplan && result.effects.isEmpty
                   }) {
                    if let question = await verifier?.requiredUserDecision() {
                        guard generation == runGeneration, !Task.isCancelled,
                              (try? pipeline.ticket.check()) != nil else { return }
                        onEvent(.needsUser(question))
                        return
                    }
                    resumedReadStream = true
                    totalToolCalls += completed.count
                    readbacks.removeAll()
                    _ = await refreshObservations(since: turnStart, confirming: true,
                        ticket: pipeline.ticket, generation: generation, allowDelta: false, delta: &readbacks)
                    guard generation == runGeneration, !Task.isCancelled,
                          (try? pipeline.ticket.check()) != nil else { return }
                    continue
                }
                if case GlideAgentError.providerRejected(.planUsageLimit, _) = error, let onPlanUsageLimit {
                    onPlanUsageLimit(error.localizedDescription)
                } else {
                    onEvent(.failed(error.localizedDescription))
                }
                return
            }
        }

        onEvent(.failed(GlideAgentError.stepLimitReached(options.maxStepsPerTurn).localizedDescription))
    }

    @discardableResult
    private func reconcilePartialTurn(pipeline: GlideExecutionBatch) async -> [(GlideToolCall, GlideToolResult)] {
        _ = await execution.drain(pipeline)
        let completed = await pipeline.replayReceipts()
        if !completed.isEmpty {
            transcript.append(.assistant(text: "", toolCalls: completed.map(\.0)))
            for (_, result) in completed {
                transcript.append(.toolResult(result))
            }
        }
        await provider.resetConnection()
        providerSyncedCount = 0
        return completed
    }
}

private actor ReadStreamProgress {
    private var calls = 0
    private var text = false
    func recordCall() { calls += 1 }
    func recordText() { text = true }
    func canResume(count: Int) -> Bool { !text && calls == count }
}

/// Local to a single user turn. Stops and new instructions start a new check.
struct GlideCompletionCheck {
    private var outstanding: [String: String] = [:]
    var hasPendingEffects: Bool { !outstanding.isEmpty }
    private var barriers: [String: String] = [:]
    private enum Obligation: Hashable {
        case effect(String), barrier(String), host(String)
    }
    private var progress: GlideRecoveryProgress<Obligation>

    init(repairsPerProgress: Int = 1) {
        progress = .init(attemptsPerProgress: repairsPerProgress)
    }

    /// After the initial allowance, more corrections require a distinct,
    /// resolved outcome. Reopening the same blocker cannot buy another retry.
    mutating func allowRepair(pending: Set<String> = []) -> Bool {
        let targets = Set(outstanding.keys.map(Obligation.effect)
            + barriers.keys.map(Obligation.barrier) + pending.map(Obligation.host))
        return progress.advance(pending: targets)
    }

    mutating func record(_ result: GlideToolResult) {
        for item in result.recoveries {
            switch item {
            case let .blocked(scope, reason) where !result.interrupted:
                barriers[scope] = reason
            case let .uncovered(scope, reason) where !result.interrupted && !result.isError:
                guard barriers[scope] != nil else { break }
                barriers[scope] = reason
            case let .resumed(scope) where !result.interrupted && !result.isError:
                barriers.removeValue(forKey: scope)
            default: break
            }
        }
        for effect in result.effects {
            switch effect {
            case let .pending(target, reason):
                outstanding[target] = reason
            case let .verified(target) where !result.isError && !result.interrupted:
                outstanding.removeValue(forKey: target)
            default: break
            }
        }
    }

    func concern(reply: String) -> String? {
        // Surface the immediate obstacle before asking to verify downstream effects.
        if let reason = barriers.values.sorted().first { return reason }
        if let reason = outstanding.values.sorted().first { return reason }
        return reply.isEmpty ? "Glide received no confirmation. Check the result before retrying." : nil
    }
}

/// Replenish the correction allowance only on distinct progress. Keep a separate
/// instance per decision point and reset it when the user changes goals.
public struct GlideRecoveryProgress<ID: Hashable & Sendable>: Sendable {
    private var previous: Set<ID>?
    private var credited = Set<ID>()
    private let attemptsPerProgress: Int
    private var remaining = 0

    public init(attemptsPerProgress: Int = 1) {
        self.attemptsPerProgress = max(1, attemptsPerProgress)
    }

    public mutating func advance(pending: Set<ID>) -> Bool {
        if let previous {
            let resolved = previous.subtracting(pending).subtracting(credited)
            guard !resolved.isEmpty else {
                guard remaining > 0 else { return false }
                remaining -= 1
                return true
            }
            credited.formUnion(resolved)
        }
        remaining = attemptsPerProgress - 1
        previous = pending
        return true
    }

    /// Reconsider autonomous alternatives only while the host is authorized.
    /// Never perform a tool call or grant permission on the user's behalf.
    public mutating func deferQuestion(authorized: Bool, alternatives: Set<ID>) -> Bool {
        authorized && !alternatives.isEmpty && advance(pending: alternatives)
    }
}

private extension GlideAgentProvider {
    func invoke(
        toolChoice: GlideToolChoice,
        instructions: String,
        tools: [GlideToolDefinition],
        transcript: [GlideTranscriptItem],
        incremental: [GlideTranscriptItem],
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn {
        if let adapter = self as? any GlideToolChoiceProvider {
            return try await adapter.runTurn(toolChoice: toolChoice, instructions: instructions, tools: tools, transcript: transcript, incremental: incremental,
                          onToolCall: onToolCall, onTextDelta: onTextDelta, onFirstToken: onFirstToken)
        }
        return try await runTurn(instructions: instructions, tools: tools, transcript: transcript, incremental: incremental,
                          onToolCall: onToolCall, onTextDelta: onTextDelta, onFirstToken: onFirstToken)
    }
}
