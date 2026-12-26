import Foundation
#if SWIFT_PACKAGE
@_exported import GlideCore
@_exported import GlideMac
#endif

/// One provider conversation, its Mac executor and a long-lived voice session.
/// The host authorizes observation and supplies the UI for each approval.
@MainActor public final class GlideAssistantSession {
    public let voice: GlideVoiceSession
    public let host: MacAgentHost
    private let options: GlideMacOptions
    private let provider: any GlideAgentProvider
    private let runtime: GlideAgentRuntime
    private let onEvent: @MainActor (GlideAgentEvent) -> Void
    private let onRequestApproval: @MainActor (UUID, String) -> Void
    private var approval: (id: UUID, reply: CheckedContinuation<Bool, Never>)?
    private var lastPhysicalActivity: ContinuousClock.Instant?
    private var activeTask: Task<Void, Never>?
    private var acceptsActions = false
    private var spoken = false
    private var generation = UUID()
    public private(set) var isRunning = false
    public private(set) var planUsageLimited = false

    /// Use the same decision policy and tool defaults as the Glide app.
    /// The host owns sign-in, permissions, review UI and any optional image sharing.
    public convenience init(provider: any GlideAgentProvider, assistantName: String,
                voice: GlideVoiceSession, maxSteps: Int = 56,
                options: GlideMacOptions = .init(includeCalculator: true),
                includeImages: @escaping @MainActor () -> Bool = { false },
                settingsValid: @escaping @MainActor () -> Bool,
                needsApproval: @escaping @MainActor () -> Bool = { true },
                onStatus: @escaping @MainActor (String, String) -> Void = { _,_ in },
                onRequestApproval: @escaping @MainActor (UUID, String) -> Void,
                onEvent: @escaping @MainActor (GlideAgentEvent) -> Void = { _ in }) {
        let policy = GlideDecisionPolicy.desktopInstructions(assistantName: assistantName,
                                                             includeCalculator: options.includeCalculator)
        self.init(provider: provider, instructions: policy, voice: voice, maxSteps: maxSteps,
                  options: options, includeImages: includeImages, settingsValid: settingsValid,
                  needsApproval: needsApproval, onStatus: onStatus,
                  onRequestApproval: onRequestApproval, onEvent: onEvent)
    }

    public init(provider: any GlideAgentProvider, instructions: String,
                voice: GlideVoiceSession, maxSteps: Int = 56, options: GlideMacOptions = .init(),
                includeImages: @escaping @MainActor () -> Bool = { false },
                settingsValid: @escaping @MainActor () -> Bool,
                needsApproval: @escaping @MainActor () -> Bool = { true },
                onStatus: @escaping @MainActor (String, String) -> Void = { _,_ in },
                onRequestApproval: @escaping @MainActor (UUID, String) -> Void,
                onEvent: @escaping @MainActor (GlideAgentEvent) -> Void = { _ in }) {
        self.options = options
        self.provider = provider
        self.voice = voice
        self.onEvent = onEvent
        self.onRequestApproval = onRequestApproval
        let owner = Owner()
        let host = MacAgentHost(
            options: options,
            includeImages: includeImages, settingsValid: settingsValid,
            followOpenedDocuments: { !needsApproval() },
            approvalCheck: { summary in
                guard let session = owner.session, session.acceptsActions, session.isRunning, settingsValid() else { return false }
                guard needsApproval() else { return true }
                return await session.review(summary)
            },
            onStatus: onStatus, onUserActivityCheck: { owner.session?.lastPhysicalActivity })
        host.requiresActionApproval = needsApproval
        host.modelOwnedCompletion = true
        self.host = host
        runtime = GlideAgentRuntime(provider: provider, executor: host, interruption: voice.interruption,
            options: .init(instructions: instructions, maxStepsPerTurn: maxSteps, modelOwnedCompletion: true, reviewPendingEffects: true,
                           incrementalObservations: options.compactObservations),
            onEvent: { event in
                // Runtime-level notifications only. Each submitted turn has its own event sink.
                if case .interrupted = event {
                    Task { @MainActor in owner.session?.onEvent(event) }
                }
            })
        owner.session = self
    }

    @MainActor private final class Owner {
        weak var session: GlideAssistantSession?
    }

    /// Install the default spoken controls. Hosts with custom local commands can
    /// route their own final transcripts to submit(_:spoken:sharingReview:).
    public func connectVoice(sharingReview: @escaping @MainActor () -> String?) {
        voice.speechStarted = { [weak self] in self?.interruptForSpeech() }
        voice.receive = { [weak self] words in
            guard let self else { return }
            switch GlideSpokenCommand(words) {
            case .stopListening: voice.stop()
            case .cancel: stop()
            case .newConversation: reset()
            case .confirmation: voice.say("Use the button to confirm.")
            case .request: submit(words, spoken: true, sharingReview: sharingReview())
            }
        }
        voice.failed = { [weak self] message in
            self?.stop(reason: message)
            self?.onEvent(.failed(message))
        }
    }

    public func recordPhysicalUserActivity() { lastPhysicalActivity = .now }
    public func warmConnection() {
        guard let responses = provider as? GlideResponsesProvider else { return }
        Task { await responses.prepare() }
    }
    public var canContinue: Bool { host.canContinue }

    /// Pass a disclosure for a fresh sharing review, or nil for authorized sharing.
    public func submit(_ text: String, spoken: Bool = false, sharingReview: String?) {
        submit(text, spoken: spoken, sharingReview: sharingReview, recipient: nil)
    }

    /// Supply only a recipient the user has authorized sharing for this turn.
    /// Names enter the provider conversation like other shared desktop context.
    public func submit(_ text: String, spoken: Bool = false, sharingReview: String?,
                       recipient: DesktopFacts.RecipientClue?) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard text.utf8.count <= 8192, host.canContinue else {
            stop()
            onEvent(.failed(text.utf8.count > 8192 ? "Shorten the request to 8,192 UTF-8 bytes or fewer." : "Access settings changed."))
            return
        }
        let continuing = isRunning && sharingReview == nil
        acceptsActions = false
        if isRunning { voice.interruption.interrupt() }
        activeTask?.cancel()
        cancelReview()
        generation = UUID()
        let id = generation
        self.spoken = spoken
        isRunning = true
        activeTask = Task { [weak self, runtime] in
            guard !Task.isCancelled else { return }
            await runtime.submitAuthorized(text, contextProvider: { @MainActor [weak self] in
                await self?.prepare(text, id: id, continuing: continuing, sharingReview: sharingReview, recipient: recipient)
            }, onPlanUsageLimit: { [weak self] message in
                Task { @MainActor in self?.handle(.failed(message), id: id, limited: true) }
            }, onEvent: { [weak self] event in
                Task { @MainActor in self?.handle(event, id: id) }
            })
        }
    }

    private func prepare(_ text: String, id: UUID, continuing: Bool, sharingReview: String?,
                         recipient: DesktopFacts.RecipientClue?) async -> String? {
        guard generation == id, !Task.isCancelled else { return nil }
        host.cleanupOverlays(keepingObservations: continuing)
        if let sharingReview, !(await review(sharingReview)) {
            if id == generation { stop(reason: "Sharing declined") }
            return nil
        }
        guard generation == id, !Task.isCancelled else { return nil }
        guard host.canContinue else { stop(reason: "Access settings changed"); return nil }
        let mentioned = options.includeAppContext ? await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let roots = fm.urls(for: .applicationDirectory, in: [.localDomainMask, .systemDomainMask, .userDomainMask])
            let names = roots.flatMap { root in
                (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                             options: .skipsHiddenFiles)) ?? []
            }.filter { $0.pathExtension == "app" }.map { $0.deletingPathExtension().lastPathComponent }
            return DesktopFacts.mentionedApps(in: text, candidates: names)
        }.value : ""
        guard generation == id, !Task.isCancelled else { return nil }
        guard host.canContinue else { stop(reason: "Access settings changed"); return nil }
        acceptsActions = true
        let clue = recipient?.context(for: text, includeAppContext: options.includeAppContext) ?? ""
        let evidence = mentioned + clue
        return host.desktopContextSummary() + (evidence.isEmpty ? "" : "\n" + evidence)
    }

    public func interruptForSpeech() {
        guard isRunning else { return }
        stop(reason: "Interrupted by speech")
    }

    public func stop(reason: String = "Stopped by user") {
        invalidate()
        Task { [runtime] in await runtime.stop(reason: reason) }
    }

    public func reset() {
        invalidate()
        Task { [runtime] in await runtime.resetConversation() }
    }

    private func invalidate() {
        generation = UUID()
        isRunning = false
        acceptsActions = false
        spoken = false
        voice.interruption.interrupt()
        activeTask?.cancel()
        activeTask = nil
        cancelReview()
        host.cleanupOverlays()
    }

    public func resolveApproval(_ id: UUID, approved: Bool) {
        guard let current = approval, current.id == id else { return }
        approval = nil
        current.reply.resume(returning: approved && host.canContinue)
    }
    private func cancelReview() {
        if let id = approval?.id { resolveApproval(id, approved: false) }
    }
    private func review(_ summary: String) async -> Bool {
        guard !Task.isCancelled, isRunning, host.canContinue else { return false }
        cancelReview()
        let id = UUID()
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                approval = (id, reply)
                onRequestApproval(id, summary)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolveApproval(id, approved: false) }
        }
        return granted && !Task.isCancelled && host.canContinue
    }

    private func handle(_ event: GlideAgentEvent, id: UUID, limited: Bool = false) {
        guard generation == id, isRunning else { return }
        planUsageLimited = limited
        let response: String?
        switch event {
        case .finished(let reply, _, _):
            host.finishObservation()
            response = reply
        case .failed(let message), .incomplete(let message), .needsUser(let message):
            host.cleanupOverlays()
            response = message
        default: response = nil
        }
        let read = spoken
        if response != nil { isRunning = false; acceptsActions = false; spoken = false }
        onEvent(event)
        if let response, read, id == generation { voice.say(response) }
    }
}
