import Foundation

/// The engine chooses the next operation. The client owns observations,
/// review, execution and receipts. Sequence numbers never come from the model.
public struct GlideDecision: Codable, Equatable {
    public enum Operation: String, Codable { case inspect, open, act, done, blocked }
    public let operation: Operation
    public let app: String
    public let window: String
    public let actions: [String]
    public let message: String

    public init(operation: Operation, app: String = "", window: String = "",
                actions: [String] = [], message: String = "") {
        self.operation = operation
        self.app = app
        self.window = window
        self.actions = actions
        self.message = message
    }
}

public struct GlideEngineSession {
    public struct Turn: Equatable {
        public let id: UUID
        public let number: UInt64
        public let prompt: String
    }
    public enum Failure: Error { case stale, exhausted, invalid, repeated }
    public let goal: String
    public private(set) var results: [String] = []
    private var sequence = GlideBatchSequence()
    private var pending: Turn?
    private var admitted: GlideDecision?
    private var previousInput: [String]?
    private var finished = false

    public init(goal: String) { self.goal = goal }

    public mutating func submit(observation: String) throws -> Turn {
        guard !finished, pending == nil else { throw Failure.stale }
        guard sequence.expected < 15 else { throw Failure.exhausted }
        let context = results.suffix(10).joined(separator: "\n")
        let turn = Turn(id: UUID(), number: sequence.expected, prompt: """
        USER GOAL
        \(goal)
        COMMAND RESULTS (oldest first)
        \(context)
        CURRENT OBSERVATION
        \(observation)
        """)
        pending = turn
        return turn
    }

    public mutating func admit(_ decision: GlideDecision, for turn: Turn) throws {
        guard !finished, pending == turn, admitted == nil else { throw Failure.stale }
        guard decision.app.count <= 120, decision.window.count <= 300,
              decision.message.count <= 1200, decision.actions.count <= 12,
              decision.actions.allSatisfy({ !$0.isEmpty && $0.count <= 500 }) else { throw Failure.invalid }
        switch decision.operation {
        case .open, .inspect:
            guard !decision.app.isEmpty, decision.actions.isEmpty else { throw Failure.invalid }
        case .act:
            guard !decision.actions.isEmpty, !decision.app.isEmpty else { throw Failure.invalid }
            let signature = [decision.app, decision.window] + decision.actions
            guard signature != previousInput else { throw Failure.repeated }
        case .done, .blocked:
            guard decision.actions.isEmpty, !decision.message.isEmpty else { throw Failure.invalid }
        }
        guard sequence.admit(turn.number) else { throw Failure.stale }
        admitted = decision
    }

    /// Consume a decision once, including a failed or stale execution.
    public mutating func report(_ result: String, for turn: Turn, issued: Bool = false) throws {
        guard pending == turn, let decision = admitted else { throw Failure.stale }
        if issued && decision.operation == .act {
            previousInput = [decision.app, decision.window] + decision.actions
        }
        results.append("#\(turn.number) \(decision.operation.rawValue) \(decision.app) \(String(result.prefix(900)))")
        finished = decision.operation == .done || decision.operation == .blocked
        pending = nil
        admitted = nil
    }

    public mutating func stop() {
        pending = nil
        admitted = nil
        finished = true
    }
}
