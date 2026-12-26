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
            throw GlideToolError.invalidParameters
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

/// Local execution facts. Providers receive the approved output and images only.
public enum GlideFactualReceipt: Sendable, Equatable {
    case saved(window: UInt32, identity: GlideFileDelivery.FileIdentity?)
    case delivered(identity: GlideFileDelivery.FileIdentity)
    case readback(window: UInt32, characters: Int)
    case blocked(window: UInt32)
}

public struct GlideToolResult: Sendable, Equatable {
    public let callID: String
    public let output: String
    public let images: [GlideImageAttachment]
    public let isError: Bool
    public let interrupted: Bool
    /// True only when the harness knows this call never reached the executor.
    public let skipped: Bool
    public let facts: [GlideFactualReceipt]
    public let effects: [GlideEffectReceipt]
    /// Fresh evidence invalidated the current plan. Preserve independent
    /// observations, but withhold writes until the next provider turn.
    public let requiresReplan: Bool
    /// A host notice withdrawing a previous observation without supplying replacement content.
    public let observationRetired: Bool
    public let recovery: GlideInputRecovery?
    public let recoveries: [GlideInputRecovery]
    /// Host-requested read-only tools for the next decision only.
    public let nextObservations: Set<String>
    /// A host-selected, untrusted text section. Never include action receipts or coordinates.
    public let excerpt: GlideObservationExcerpt?

    public init(callID: String, output: String, images: [GlideImageAttachment] = [],
                isError: Bool = false, interrupted: Bool = false, effect: GlideEffectReceipt? = nil, effects: [GlideEffectReceipt] = [],
                recovery: GlideInputRecovery? = nil, recoveries: [GlideInputRecovery] = [], requiresReplan: Bool = false,
                nextObservations: Set<String> = [], facts: [GlideFactualReceipt] = [], skipped: Bool = false,
                excerpt: GlideObservationExcerpt? = nil, observationRetired: Bool = false) {
        self.observationRetired = observationRetired && requiresReplan && images.isEmpty
        self.excerpt = excerpt
        self.skipped = skipped
        self.facts = facts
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

public enum GlideToolError: Error { case invalidParameters }

/// Host-side desktop / environment tool executor.
public protocol GlideToolExecutor: Sendable {
    var tools: [GlideToolDefinition] { get }
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult
}

/// Sequential batch progress. Returning from dispatch does not verify a UI effect.
/// At most one action can be in flight. The remaining suffix never ran.
public struct GlideActionProgress {
    private let total: Int
    public private(set) var dispatched = 0
    private var inFlight = false

    public init(total: Int) { self.total = total }

    public mutating func begin() { inFlight = true }

    /// Only for a proven rejection before any input. Unknown dispatch
    /// and cancellation must retain the in-flight warning.
    public mutating func rejectedBeforeDispatch() { inFlight = false }

    public mutating func returned() {
        dispatched += 1
        inFlight = false
    }

    /// A suffix was skipped after input, or the last dispatch is uncertain.
    /// A consumer must reconsider queued actions against the resulting state.
    public var partialDispatch: Bool { inFlight || (dispatched > 0 && dispatched < total) }

    public var receipt: String {
        var text = "Dispatch returned for \(dispatched)/\(total) actions."
        if inFlight { text += " Action \(dispatched + 1) may have taken effect." }
        let firstSkipped = dispatched + (inFlight ? 2 : 1)
        if firstSkipped == total { text += " Action \(total) skipped." }
        if firstSkipped < total { text += " Actions \(firstSkipped)-\(total) skipped." }
        return text
    }
}

/// Only equal scopes in one retained user turn may share a baseline.
/// Scope components are local metadata and are never sent to the provider.
public struct GlideObservationExcerpt: Sendable, Equatable {
    private let scope: [String]
    public let text: String
    public let partial: Bool

    /// The host supplied matching rows outside this excerpt and supports
    /// a separate document read for the surrounding page.
    public let hasSeparateFieldReadback: Bool

    public init(scope: [String], text: String, partial: Bool = false, hasSeparateFieldReadback: Bool = false) {
        self.hasSeparateFieldReadback = hasSeparateFieldReadback
        self.scope = scope
        self.text = text
        self.partial = partial
    }

    public func sharesScope(with other: Self) -> Bool {
        !scope.isEmpty && scope.elementsEqual(other.scope) { $0.utf8.elementsEqual($1.utf8) }
    }
}
