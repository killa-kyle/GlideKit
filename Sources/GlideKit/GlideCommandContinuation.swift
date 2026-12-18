import Foundation

/// Single-owner handoff from a navigation command to a locally validated plan.
/// Bind only after observing the destination. A claim never authorizes dispatch.
@MainActor public final class GlideCommandContinuation {
    public enum Rejection: String, Error, Sendable {
        case noPlan, reviewRequired, staleTurn, targetChanged, incompleteView, inactive
        case invalidPlan, keyPolicy, focusChanged, editorChanged, unsupported, consumed, overlay
        case launchFailed, titleMismatch, viewChanged, checkpoint
    }
    private let origin: UUID
    private let opening: GlideDecision?
    private let actions: [String]
    private var destination: GlideObservation?
    private var consumed = false
    public let blank: Bool
    public let reply: String?

    public init(turn: GlideEngineSession.Turn, actions: [String], blank: Bool, reply: String?,
                opening: GlideDecision? = nil) {
        self.opening = opening
        self.origin = turn.id
        self.actions = actions
        self.blank = blank
        self.reply = reply
    }

    /// An unnamed literal write must resolve to an empty editor. Never relax
    /// a named target and never infer an editor from a future step in the goal.
    public convenience init(turn: GlideEngineSession.Turn, response: GlideContinuousLoop.Response) {
        let literal = response.afterOpen.count == 1 &&
            response.afterOpen[0].trimmingCharacters(in:.whitespacesAndNewlines).lowercased().hasPrefix("type ")
        self.init(turn:turn, actions:response.afterOpen,
                  blank:response.windowTarget == .blankEditor || (response.windowTarget == .focused && literal),
                  reply:response.onVerifiedWrite)
    }

    /// An intervening capture must not silently rebind a queued command.
    @discardableResult public func bind(after turn: GlideEngineSession.Turn, to frame: GlideObservation) -> Bool {
        guard !consumed, destination == nil, origin == turn.id, frame.overlay == nil else {
            consumed = true
            return false
        }
        destination = frame
        return true
    }

    public func claim(in session: GlideEngineSession, for turn: GlideEngineSession.Turn,
                      frame: GlideObservation, app: String, title: String) throws -> GlideDecision {
        guard !consumed else {throw Rejection.consumed}
        consumed = true
        guard session.awaiting(turn), let receipt = session.receipts.last,
              receipt.turnID == origin, receipt.number + 1 == turn.number,
              receipt.decision.operation == .open else {throw Rejection.staleTurn}
        guard frame.overlay == nil else {throw Rejection.overlay}
        guard opening == nil || opening == receipt.decision,
              destination == frame, receipt.decision.app == app,
              receipt.decision.window.isEmpty || receipt.decision.window == title else {
            throw Rejection.targetChanged
        }
        guard !actions.isEmpty, actions.count <= GlideDecision.planLimit,
              actions.allSatisfy({(1...500).contains($0.count)}),
              let plan = try? GlideDesktopPrompt.expandedPlan(.init(operation:.act,app:app,
                  window:receipt.decision.window,actions:actions)) else {throw Rejection.invalidPlan}
        return plan
    }
}
