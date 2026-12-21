#if SWIFT_PACKAGE
import GlideHarness
#endif
import Foundation

/// Control messages belong to the inference session, never to the desktop executor.
public struct GlideAgentDecision: Decodable {
    enum Outcome: String, Decodable { case completed, blocked }
    let outcome: Outcome
    let answer: String
    let evidence: String

    public static let tool = try! GlideToolDefinition(
        name: "finish_task",
        description: "Call alone after reviewing results. Complete only when the user's goal is met. Blocked requires a concrete obstacle after reasonable alternatives. Use the host's question tool for a necessary user choice.",
        parameters: [
            "type": "object", "additionalProperties": false,
            "properties": [
                "outcome": ["type": "string", "enum": ["completed", "blocked"]] as [String: Any],
                "answer": ["type": "string", "description": "Final user-facing answer. Include the requested information or the specific blocker and partial results."],
                "evidence": ["type": "string", "description": "Brief observed result or blocker. For conversation only, identify the relevant context."]
            ] as [String: Any],
            "required": ["outcome", "answer", "evidence"]
        ])

    static func parse(_ call: GlideToolCall) -> Self? {
        guard let decision = try? call.decode(Self.self),
              !decision.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !decision.evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return decision
    }
}

/// Optional evidence for the agent to reconsider before accepting a blocker.
/// The host supplies observations only and cannot schedule a retry.
public protocol GlideRecoveryContext: GlideToolExecutor {
    func recoveryContext() async -> String?
}
