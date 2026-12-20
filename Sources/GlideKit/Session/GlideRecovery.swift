import Foundation

/// Per-task recovery accounting. Call after a fresh observation, never
/// from a proposed action. A receipt alone does not prove progress.
public struct GlideRecovery: Sendable {
    public enum Cause: String, Sendable {
        case focus, obstruction, content, layout, repaint, connection, interruption, repeated, uncertain
    }
    public enum Next: Equatable, Sendable {
        case inspectEffect, refocus, replan, pause
    }
    private struct Key: Hashable, Sendable {
        let target: UUID
        let cause: Cause
    }
    private var attempts: [Key:Int] = [:]
    public init() {}

    public mutating func confirmedProgress() {
        attempts.removeAll(keepingCapacity:true)
    }

    /// Allow one fresh plan and one alternate approach per unresolved
    /// blocker. Changing frames or cycling between targets is not progress.
    /// The enclosing session still owns the absolute deadline and step limit.
    public mutating func observe(target:UUID, cause:Cause, inputUnverified:Bool) -> Next {
        let key = Key(target:target,cause:cause)
        attempts[key,default:0] += 1
        guard attempts[key,default:0] <= 2 else {return .pause}
        if inputUnverified {return .inspectEffect}
        return cause == .focus ? .refocus : .replan
    }
}
