import Foundation

/// A single speculative, observation-free routing request. Only a matching
/// committed first turn can take its result. No admission or dispatch here.
@MainActor public final class GlideRoutePreparation {
    public struct Route:Sendable {
        public let decision:GlideDecision
        public let outcome:GlideEngineCommand.Outcome

        public init?(decision:GlideDecision,outcome:GlideEngineCommand.Outcome) {
            guard decision.operation == .inspect || decision.operation == .open,
                  !decision.app.isEmpty, decision.actions.isEmpty, decision.message.isEmpty else {return nil}
            self.decision = decision
            self.outcome = outcome
        }
    }

    public typealias Predict = @Sendable (GlideEngineSession.Turn,String,Bool) async throws -> Route?
    private let predict:Predict
    private var pending:Task<Route?,Never>?
    private var request:(goal:String,prompt:String,readOnly:Bool)?
    private var claimed = false

    public init(predict:@escaping Predict) {self.predict = predict}
    deinit {pending?.cancel()}

    public func cancel() {
        pending?.cancel()
        pending = nil
        request = nil
        claimed = true
    }

    /// No window, history or live input is required before the user submits.
    public func stage(goal:String,readOnly:Bool) {
        guard !claimed, pending == nil, !goal.isEmpty else {return}
        var session = GlideEngineSession(goal:goal)
        guard let turn = try? session.submit(observation:GlideDesktopPrompt.initialObservation) else {return}
        request = (goal,turn.prompt,readOnly)
        pending = Task { [predict] in
            guard !Task.isCancelled else {return nil}
            return try? await predict(turn,goal,readOnly)
        }
    }

    public func take(for turn:GlideEngineSession.Turn,goal:String,readOnly:Bool) async throws -> Route? {
        guard !claimed else {return nil}
        claimed = true
        defer {cancel()}
        try Task.checkCancellation()
        guard turn.number == 0, turn.context == nil else {return nil}
        if let request {
            guard request.goal.utf8.elementsEqual(goal.utf8), request.readOnly == readOnly,
                  request.prompt.utf8.elementsEqual(turn.prompt.utf8) else {return nil}
        } else {
            // A commit during debounce can use the warm provider immediately.
            var fresh = GlideEngineSession(goal:goal)
            let expected = try fresh.submit(observation:GlideDesktopPrompt.initialObservation)
            guard expected.prompt.utf8.elementsEqual(turn.prompt.utf8) else {return nil}
            pending = Task { [predict] in try? await predict(turn,goal,readOnly) }
        }
        guard let task = pending else {return nil}
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {task.cancel()}
        try Task.checkCancellation()
        guard !task.isCancelled else {return nil}
        return result
    }
}
