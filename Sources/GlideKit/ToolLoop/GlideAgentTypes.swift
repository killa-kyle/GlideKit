#if SWIFT_PACKAGE
import GlideHarness
#endif
import Foundation

/// Ordered, replayable conversation log owned by `GlideAgentRuntime`.
public enum GlideTranscriptItem: Sendable, Equatable {
    case user(text: String, images: [GlideImageAttachment])
    case assistant(text: String, toolCalls: [GlideToolCall])
    case toolResult(GlideToolResult)

    /// Retain only the most recent `keepingLatest` images across the transcript so
    /// full-history reconnects stay fast and compact while preserving all text receipts.
    public static func pruningImages(_ items: [GlideTranscriptItem], keepingLatest limit: Int) -> [GlideTranscriptItem] {
        guard limit >= 0 else { return items }
        var remaining = limit
        var result = items
        for index in result.indices.reversed() {
            switch result[index] {
            case .user(let text, let images) where !images.isEmpty:
                if remaining <= 0 {
                    result[index] = .user(text: text, images: [])
                } else if images.count <= remaining {
                    remaining -= images.count
                } else {
                    result[index] = .user(text: text, images: Array(images.suffix(remaining)))
                    remaining = 0
                }
            case .toolResult(let r) where !r.images.isEmpty:
                if remaining <= 0 {
                    result[index] = .toolResult(GlideToolResult(
                        callID: r.callID, output: r.output, images: [],
                        isError: r.isError, interrupted: r.interrupted, effects: r.effects, recoveries: r.recoveries,
                        requiresReplan: r.requiresReplan, nextObservations: r.nextObservations, facts: r.facts, skipped: r.skipped))
                } else if r.images.count <= remaining {
                    remaining -= r.images.count
                } else {
                    result[index] = .toolResult(GlideToolResult(
                        callID: r.callID, output: r.output,
                        images: Array(r.images.suffix(remaining)),
                        isError: r.isError, interrupted: r.interrupted, effects: r.effects, recoveries: r.recoveries,
                        requiresReplan: r.requiresReplan, nextObservations: r.nextObservations, facts: r.facts, skipped: r.skipped))
                    remaining = 0
                }
            default:
                break
            }
        }
        return result
    }
}

/// Terminal output of a single model turn.
public struct GlideProviderTurn: Sendable {
    public let text: String
    public let toolCalls: [GlideToolCall]
    public let usage: GlideResponseUsage?

    public init(text: String, toolCalls: [GlideToolCall], usage: GlideResponseUsage? = nil) {
        self.text = text
        self.toolCalls = toolCalls
        self.usage = usage
    }
}

/// Observable lifecycle events emitted by `GlideAgentRuntime`.
public enum GlideAgentEvent: Sendable {
    case started(goal: String)
    case modelRequest(step: Int)
    case firstToken(Duration)
    case assistantDelta(String)
    case toolStarted(GlideToolCall)
    case toolFinished(GlideToolCall, GlideToolResult, Duration)
    case usage(GlideResponseUsage)
    case interrupted(reason: String)
    case needsUser(String)
    case incomplete(String)
    case finished(reply: String, steps: Int, toolCalls: Int)
    case failed(String)
}

/// Provider abstraction supporting persistent WebSockets, HTTP SSE, or local models.
public protocol GlideAgentProvider: Sendable {
    func runTurn(
        instructions: String,
        tools: [GlideToolDefinition],
        transcript: [GlideTranscriptItem],
        incremental: [GlideTranscriptItem],
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn

    func resetConnection() async
    func stop() async
}

public enum GlideProviderRejection: String, Sendable {
    case planUsageLimit, limit, access, unavailable, invalidRequest, refused, incomplete, failed
}

public enum GlideAgentError: LocalizedError, Sendable {
    case invalidConfiguration(String)
    case providerRejected(GlideProviderRejection, String)
    case transport(String)
    case timedOut
    case cancelled
    case stepLimitReached(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg): return msg
        case .providerRejected(let kind, let detail):
            switch kind {
            case .planUsageLimit:
                return "ChatGPT paused plan usage for this app. Check Connected App Limits and whether approved apps can use credits after reaching your usage limit."
            case .limit: return "Usage or rate limit reached."
            case .access: return "Authentication or model permission denied."
            case .unavailable: return "Model service is temporarily unavailable."
            case .invalidRequest: return detail.isEmpty ? "Provider rejected the request format." : detail
            case .refused: return "Model declined the requested step."
            case .incomplete: return "Model response ended before completing."
            case .failed: return detail.isEmpty ? "Model request failed." : detail
            }
        case .transport(let msg): return msg
        case .timedOut: return "Model timed out before returning a response."
        case .cancelled: return "Stopped."
        case .stepLimitReached(let limit): return "Reached the \(limit)-step limit for this request."
        }
    }
}

/// Explicit wire instruction. The adapter never needs to recognize a tool name.
public enum GlideToolChoice: String, Sendable {
    case auto, required

    static func legacy(tools: [GlideToolDefinition], items: [GlideTranscriptItem]) -> Self {
        if tools.contains(GlideAgentDecision.tool) { return .required }
        var requested = Set<String>()
        for item in items.reversed() {
            guard case .toolResult(let result) = item else { break }
            requested.formUnion(result.nextObservations)
        }
        return !tools.isEmpty && tools.allSatisfy { $0.isReadOnly && requested.contains($0.name) }
            ? .required : .auto
    }
}

/// Existing external providers remain source-compatible.
public protocol GlideToolChoiceProvider: GlideAgentProvider {
    func runTurn(
        toolChoice: GlideToolChoice,
        instructions: String,
        tools: [GlideToolDefinition],
        transcript: [GlideTranscriptItem],
        incremental: [GlideTranscriptItem],
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn
}

public extension GlideToolChoiceProvider {
    func runTurn(
        instructions: String,
        tools: [GlideToolDefinition],
        transcript: [GlideTranscriptItem],
        incremental: [GlideTranscriptItem],
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn {
        try await runTurn(toolChoice: .auto, instructions: instructions, tools: tools, transcript: transcript, incremental: incremental,
                          onToolCall: onToolCall, onTextDelta: onTextDelta, onFirstToken: onFirstToken)
    }
}

extension GlideToolResult {
    /// Share only control state. Local identities, scope strings, reasons and raw
    /// verification facts may contain private data. The tool body remains verbatim.
    public var providerOutput: String {
        var fields: [String] = []
        if skipped { fields.append("dispatch=skipped") }
        if interrupted { fields.append("status=interrupted") }
        else if isError && !skipped { fields.append("status=error") }
        if requiresReplan { fields.append("plan=invalidated") }
        for effect in effects {
            switch effect {
            case .pending: fields.append("effect=pending")
            case .verified: fields.append("effect=verified")
            }
        }
        for recovery in recoveries {
            switch recovery {
            case .blocked: fields.append("input=blocked")
            case .uncovered: fields.append("input=uncovered_unfinished")
            case .resumed: fields.append("input=resumed")
            }
        }
        guard !fields.isEmpty else { return output }
        return "[execution " + fields.joined(separator: " ") + "]\n" + output
    }
}
