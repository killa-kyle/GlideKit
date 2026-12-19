import Foundation
import Combine

/// Raw diagnostics exclude prompts and field values. An optional activity
/// caption can include user text and must stay separate from exported metrics.
@MainActor public final class GlideDebugLog: ObservableObject {
    public enum Phase: String, Sendable {
        case observe, validate, select, input, execute, replan
        case restoreFocus = "Restore original window"
        case frameToRequest = "frame-to-request"
        case oldestSent = "Oldest image to socket write"
        case captureSpread = "Time between source images"
        case replacementSent = "Invalidation to replacement write"
        case observationSent = "Observation to socket write"
        case observationOutput = "Observation to first output"
        case observationReady = "Observation to decision ready"
        case firstRead = "Inspection router"
        case firstChunk = "First chunk"
        case generation = "First to last text"
        case completion = "Last text to response"
        case routeTimeout = "route-timeout"
    }
    public enum Event {
        case started
        case launch(GlideContinuousLoop.LaunchIntent.Mode, GlideContinuousLoop.LaunchIntent.Reason)
        case request(Int)
        case memory(Int)
        case duration(Phase, Duration)
        case review(GlideInferenceFeedback.ReviewStatus, Duration)
        case stream(UInt64, Int)
        case plan(Int, Int)
        case delivery(GlideEngineSession.Delivery)
        case commands([GlideCommandResult])
        case decision(Int, GlideDecision.Operation, Int, Duration)
        case queue(Int), continued(Int), fallback, refresh
        case rejected(GlideCommandContinuation.Rejection)
        case activity
        case commandResult(GlideCommandResult.Status,Bool)
        case targets(Int, Int)
        case ended(Int, Int, Bool)

        private func seconds(_ duration: Duration) -> String {
            let parts = duration.components
            return String(format:"%.3f s",Double(parts.seconds) + Double(parts.attoseconds)/1e18)
        }
        public var line: String {
            switch self {
            case .started: return "Task started"
            case .activity: return "Activity"
            case .review(let status,let elapsed): return "Local review · "+status.rawValue+" · "+seconds(elapsed)
            case .commandResult(let status,let issued):
                return "Receipt  ·  "+status.rawValue+(issued ? "  ·  input issued" : "  ·  no input")
            case .launch(let mode,let reason): return "Launch  ·  "+mode.rawValue+"  ·  "+reason.rawValue
            case .memory(let revision): return "Task memory · revision \(revision)"
            case .request(let n): return "Request #\(n)"
            case .duration(let phase,let elapsed): return "\(phase.rawValue)  \(seconds(elapsed))"
            case .stream(let count,let bytes): return "Response events \(count)  ·  \(bytes) bytes"
            case .plan(let items,let expanded): return "Plan items \(items)  ·  expanded \(expanded)"
            case .delivery(let evidence): return evidence.summary
            case .commands(let results):
                let counts = Dictionary(grouping:results,by:\.status)
                return "Commands  ·  " + counts.keys.sorted {$0.rawValue < $1.rawValue}.map {
                    "\(counts[$0]?.count ?? 0) \($0.rawValue)"
                }.joined(separator:"  ·  ")
            case .decision(let n,let op,let count,let duration):
                return "#\(n)  \(op.rawValue)  ·  \(count) actions  ·  \(seconds(duration))"
            case .queue(let n): return "Continuation proposed  ·  \(n) items"
            case .continued(let n): return "Continued locally  ·  \(n) actions"
            case .rejected(let reason): return "Continuation  ·  "+reason.rawValue
            case .fallback: return "Continuation dropped  ·  requesting a new plan"
            case .refresh: return "View changed  ·  refreshing"
            case .targets(let blocked,let total): return "Covered controls  \(blocked)/\(total)"
            case .ended(let calls,let batches,let done):
                return "\(done ? "Done" : "Stopped")  ·  \(calls) requests  ·  \(batches) batches"
            }
        }
    }
    public struct Entry: Identifiable {
        public let id: UInt64
        public let event: Event
        public let text: String
        public let activity:String?
    }

    public var enabled = false
    public var includesActivity = false
    @Published public private(set) var entries: [Entry] = []
    private let capacity: Int
    private var serial: UInt64 = 0
    private var start = ContinuousClock.now
    public init(capacity: Int = 500) { self.capacity = max(1,capacity) }

    public func describe(_ caption:@autoclosure () -> String) {
        guard enabled,includesActivity else {return}
        record(.activity,activity:caption())
    }

    public func record(_ event: Event,activity:String? = nil) {
        guard enabled else {return}
        if case .started = event {start = .now}
        let time = start.duration(to:.now).components
        let prefix = String(format:"%7.3f",Double(time.seconds) + Double(time.attoseconds)/1e18)
        serial &+= 1
        if entries.count >= capacity {entries.removeFirst()}
        entries.append(Entry(id:serial,event:event,text:prefix+"  "+event.line,
                             activity:includesActivity ? activity.map {String($0.prefix(600))} : nil))
    }

    public func clear() { entries.removeAll(); start = .now }
}
