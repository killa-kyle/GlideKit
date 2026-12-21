import Foundation

/// Provider-independent tool schema definition.
public struct GlideToolDefinition: Sendable, Equatable {
    public let name: String
    public let description: String
    /// Canonical JSON-encoded object schema for the tool parameters.
    public let parametersJSON: Data
    /// Read-only tools can run concurrently with other adjacent read-only tools
    /// in the same model turn while mutating tools remain strictly serialized.
    public let isReadOnly: Bool

    public init(name: String, description: String, parameters: [String: Any], isReadOnly: Bool = false) throws {
        self.name = name
        self.description = description
        self.parametersJSON = try JSONSerialization.data(withJSONObject: parameters, options: [.sortedKeys])
        self.isReadOnly = isReadOnly
    }

    public func parametersObject() throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: parametersJSON) as? [String: Any] else {
            throw GlideAgentError.invalidConfiguration("Tool parameters must be a JSON object.")
        }
        return object
    }
}

/// One completed tool call emitted by a model provider.
public struct GlideToolCall: Sendable, Equatable {
    public let id: String
    public let name: String
    public let arguments: Data

    public init(id: String, name: String, arguments: Data) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: arguments)
    }
}

/// A validated JPEG image attached to a user turn or tool result.
public struct GlideImageAttachment: Sendable, Equatable {
    public let label: String
    public let jpeg: Data

    public init(label: String, jpeg: Data) throws {
        guard jpeg.count <= 2_097_152,
              jpeg.starts(with: [0xff, 0xd8, 0xff]),
              jpeg.suffix(2).elementsEqual([0xff, 0xd9]) else {
            throw GlideFrameError.invalidFrame
        }
        self.label = label
        self.jpeg = jpeg
    }

    public var dataURL: String {
        "data:image/jpeg;base64," + jpeg.base64EncodedString()
    }
}

/// Structured result of executing one tool call on the host.
public enum GlideEffectReceipt: Sendable, Equatable {
    /// The executor scopes an effect to a stable target. An unrelated successful
    /// operation cannot discharge an outstanding verification.
    case pending(target: String, reason: String)
    case verified(target: String)
}

/// A recoverable barrier to input, independent of document verification.
/// Scope must identify the resource, not the transient call or frame.
public enum GlideInputRecovery: Sendable, Equatable {
    case blocked(scope: String, reason: String)
    /// The target is accessible again, but skipped input is still outstanding.
    case uncovered(scope: String, reason: String)
    /// Emit only after the executor confirms progress past this barrier.
    case resumed(scope: String)
}

public struct GlideToolResult: Sendable, Equatable {
    public let callID: String
    public let output: String
    public let images: [GlideImageAttachment]
    public let isError: Bool
    public let interrupted: Bool
    public let effects: [GlideEffectReceipt]
    /// Fresh evidence invalidated the current plan. Preserve independent
    /// observations, but withhold writes until the next provider turn.
    public let requiresReplan: Bool
    public let recovery: GlideInputRecovery?
    public let recoveries: [GlideInputRecovery]
    /// Host-requested read-only tools for the next decision only.
    public let nextObservations: Set<String>

    public init(callID: String, output: String, images: [GlideImageAttachment] = [],
                isError: Bool = false, interrupted: Bool = false, effect: GlideEffectReceipt? = nil, effects: [GlideEffectReceipt] = [],
                recovery: GlideInputRecovery? = nil, recoveries: [GlideInputRecovery] = [], requiresReplan: Bool = false,
                nextObservations: Set<String> = []) {
        self.nextObservations = nextObservations
        self.requiresReplan = requiresReplan
        self.recovery = recovery ?? recoveries.first
        self.recoveries = recoveries + (recovery.map { [$0] } ?? [])
        self.callID = callID
        self.output = output
        self.images = images
        self.isError = isError
        self.interrupted = interrupted
        self.effects = effects + (effect.map { [$0] } ?? [])
    }
}

public enum GlideFrameError: Error { case invalidFrame }

public enum GlideProviderRejection: String, Sendable {
    case limit, access, unavailable, invalidRequest, refused, incomplete, failed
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

/// Host-side desktop / environment tool executor.
public protocol GlideToolExecutor: Sendable {
    var tools: [GlideToolDefinition] { get }
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult
}
