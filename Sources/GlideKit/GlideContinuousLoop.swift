import Foundation

/// An ordered continuation from a completed engine response. The host still
/// observes and admits every decision. No partial stream event can run input.
public struct GlideContinuousLoop {
    public init() {}
    private var queue: [GlideDecision] = []
    private var after: UUID?
    public var remaining: Int { queue.count }

    public mutating func discard() {
        queue.removeAll()
        after = nil
    }

    /// The first decision uses the usual admission path. Follow-ups never
    /// include terminal claims. A fresh model turn verifies the outcome.
    public mutating func enqueue(_ steps: [GlideDecision], after turn: GlideEngineSession.Turn) throws {
        discard()
        guard steps.count <= 4 else {throw GlideEngineSession.Failure.invalid}
        let checked = try steps.map { step -> GlideDecision in
            guard !step.app.isEmpty, step.app.count <= 120, step.window.count <= 300,
                  step.message.isEmpty else {throw GlideEngineSession.Failure.invalid}
            switch step.operation {
            case .open, .inspect:
                guard step.actions.isEmpty else {throw GlideEngineSession.Failure.invalid}
            case .act:
                guard !step.actions.isEmpty, step.actions.allSatisfy({(1...500).contains($0.count)}) else {
                    throw GlideEngineSession.Failure.invalid
                }
            default: throw GlideEngineSession.Failure.invalid
            }
            return try GlideDesktopPrompt.expandedPlan(step)
        }
        queue = checked
        after = turn.id
    }

    /// Supply a fresh view after the preceding receipt. A mismatch invalidates
    /// the entire tail and leaves the current turn available for inference.
    public mutating func next(in session: GlideEngineSession, for turn: GlideEngineSession.Turn,
                              app: String, window: String, observed: Bool) -> GlideDecision? {
        guard let step = queue.first else {return nil}
        guard observed, session.awaiting(turn), let receipt = session.receipts.last,
              receipt.turnID == after, receipt.number + 1 == turn.number,
              receipt.decision.app == app,
              receipt.decision.window.isEmpty || receipt.decision.window == window,
              receipt.decision.operation == .open || receipt.decision.operation == .inspect ||
                (receipt.decision.operation == .act && receipt.completed == receipt.decision.actions.count),
              step.operation != .act || (step.app == app && (step.window.isEmpty || step.window == window))
        else {discard();return nil}
        queue.removeFirst()
        after = turn.id
        return step
    }

    /// OAuth adapter for the common open → input pair. The base schema and
    /// ordinary navigation semantics stay unchanged for existing clients.
    public static var schema: [String:Any] {
        var schema = GlideDesktopPrompt.planSchema
        var fields = schema["properties"] as? [String:Any] ?? [:]
        fields["afterOpen"] = fields["actions"]
        schema["properties"] = fields
        schema["required"] = fields.keys.sorted()
        return schema
    }

    public static let instructions = """
    Include afterOpen (array of action strings) in every decision. Default []. When opening a named app, include the next predictable keyboard actions in afterOpen if the user specified the input and it does not depend on reading the destination. For predictable keyboard entry, use ["keys abc123"] with the entire contiguous string (allowed characters a-z, 0-9, + - * / = . with no spaces). Use ASCII operators. Optional "press escape" first to clear and "press return" last to evaluate. Each character counts as one key, up to 36 including special keys. Do not split at 12. The client observes between batches. For writing into a requested blank document use one type "literal" in afterOpen. Glide will observe the destination first and drop the continuation if it cannot bind it. Keep actions empty on open. Leave afterOpen empty for all other operations, shortcuts, forms, submissions and steps requiring new information. Verify results on the next observation.
    """

    public struct Response: Decodable {
        public let afterOpen: [String]
    }
}
