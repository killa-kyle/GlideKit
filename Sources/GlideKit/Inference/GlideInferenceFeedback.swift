import Foundation

/// One instance per instruction. A new observation retires the previous
/// evaluation. Local advice may ask for recovery but never authorizes input.
@MainActor public final class GlideInferenceFeedback {
    public enum Advice:String, Sendable {
        case inspect = "Check the current state before continuing. Do not repeat uncertain input."
        case obstruction = "Check for an unexpected dialog or window before proceeding. Preserve unrelated work."
        case wrongTarget = "Reestablish the requested target before proceeding. Do not replay input."
    }
    public typealias Evaluate = @Sendable (_ before:String,_ after:String) async throws -> Advice?
    public enum Phase:Sendable {case sent, firstOutput, ready}
    public enum Failure:Error {case superseded}
    /// Durations describe the exact evidence submitted for this decision,
    /// independent of when the host finished assembling its observation.
    public struct EvidenceTiming:Sendable {
        public let count:Int
        public let oldestAge:Duration
        public let spread:Duration
        public let sinceInvalidation:Duration?
    }
    private var evidence:(count:Int,oldest:ContinuousClock.Instant,newest:ContinuousClock.Instant,invalidated:ContinuousClock.Instant?)?
    public var onEvidence:(@MainActor (Phase,EvidenceTiming)->Void)?
    private var observed:ContinuousClock.Instant?
    private var scene:UUID?
    private var request:UUID?
    private var evaluation:Task<Void,Never>?
    public enum ReviewStatus:String,Sendable {
        case advised, noAdvice, failed, late, superseded
    }
    /// Reports one terminal outcome per started evaluation, without its input.
    public var onReview:(@MainActor (ReviewStatus,Duration)->Void)?
    private var reviewStart:ContinuousClock.Instant?
    private func endReview(_ status:ReviewStatus) {
        guard let start = reviewStart else {return}
        reviewStart = nil
        evaluation?.cancel()
        evaluation = nil
        onReview?(status,start.duration(to:.now))
    }
    public var reviewFinished:Bool {evaluation == nil}
    private var advice:Advice?
    private var emitted = Set<Phase>()
    private let measure:@MainActor (Phase,Duration)->Void

    public init(measure:@escaping @MainActor (Phase,Duration)->Void) {self.measure = measure}
    deinit {evaluation?.cancel()}

    public func observe(scene:UUID, at time:ContinuousClock.Instant = .now) {
        endReview(.superseded)
        advice = nil
        request = nil
        self.scene = scene
        observed = time
    }

    /// Work in parallel with capture and turn preparation. Never hold the
    /// remote request waiting for a second model.
    public func review(scene:UUID,before:String,after:String,using evaluate:@escaping Evaluate) {
        guard self.scene == scene, request == nil else {return}
        endReview(.superseded)
        reviewStart = .now
        advice = nil
        evaluation = Task { [weak self] in
            guard !Task.isCancelled else {return}
            let result:Advice?
            do {result = try await evaluate(before,after)}
            catch {
                guard !Task.isCancelled, let self, self.scene == scene else {return}
                self.endReview(.failed)
                return
            }
            guard !Task.isCancelled, let self, self.scene == scene else {return}
            self.advice = result
            self.endReview(result == nil ? .noAdvice : .advised)
        }
    }

    public struct Request:Sendable {
        fileprivate let id:UUID
        public let scene:UUID
        public let advice:Advice?
    }

    public func begin(scene:UUID) throws -> Request {
        guard self.scene == scene else {throw Failure.superseded}
        // Let a pending review overlap generation for this observation.
        // A retry cancels work attached to the previous request.
        if request != nil {endReview(.superseded); advice = nil}
        let id = UUID()
        request = id
        emitted.removeAll()
        evidence = nil
        return Request(id:id,scene:scene,advice:advice)
    }

    /// Sample again after preparing observations without delaying the remote request.
    /// Keep the review open for local recovery when the command arrives.
    public func latestAdvice(for source:Request) throws -> Advice? {
        try validate(source)
        return advice
    }

    /// Take the latest local assessment without waiting for it. A retry
    /// or scene change must never inherit a late response from this request.
    public func finishReview(for source:Request) throws -> Advice? {
        try validate(source)
        endReview(.late)
        defer {advice = nil}
        return advice
    }

    public func validate(_ source:Request) throws {
        guard source.id == request, source.scene == scene else {throw Failure.superseded}
    }

    /// Bind once after all refreshes, before the transport writes. No raw
    /// pixels, window titles or application identifiers are retained.
    @discardableResult public func bindEvidence(_ captures:[ContinuousClock.Instant],for source:Request,
                                                invalidated:ContinuousClock.Instant? = nil) throws -> Bool {
        try validate(source)
        guard evidence == nil, emitted.isEmpty, let oldest = captures.min(), let newest = captures.max(),
              newest <= .now, invalidated.map({$0 <= oldest}) ?? true else {return false}
        evidence = (captures.count,oldest,newest,invalidated)
        return true
    }

    /// Intervals start at observation. A write to a socket proves transport
    /// submission only. A response does not establish what a model understood.
    public func record(_ phase:Phase, for source:Request, at time:ContinuousClock.Instant = .now) throws {
        try validate(source)
        guard let observed, time >= observed, emitted.insert(phase).inserted else {return}
        if let evidence, time >= evidence.newest {
            onEvidence?(phase,EvidenceTiming(count:evidence.count,
                oldestAge:evidence.oldest.duration(to:time),spread:evidence.oldest.duration(to:evidence.newest),
                sinceInvalidation:evidence.invalidated?.duration(to:time)))
        }
        measure(phase,observed.duration(to:time))
    }
}

/// A change to one stable, non-editable source. Detect a verbatim stale
/// answer without inferring the task, rewriting its answer or issuing input.
public struct GlideReadingChange: Sendable {
    public let previous:String
    public let current:String

    public init?(previous:String,current:String) {
        func clean(_ text:String) -> String {
            text.filter { !$0.unicodeScalars.allSatisfy { $0.properties.isBidiControl } }
                .trimmingCharacters(in:.whitespacesAndNewlines)
        }
        let old = clean(previous), new = clean(current)
        guard !old.isEmpty, !new.isEmpty, old != new, old.count <= 160, new.count <= 160 else {return nil}
        self.previous = old
        self.current = new
    }

    /// Require the old reading as a distinct token. A longer current value
    /// may share its prefix, and an explanation can legitimately cite both.
    public func citesOnlyPrevious(_ answer:String) -> Bool {
        func mentions(_ value:String) -> Bool {
            let literal = NSRegularExpression.escapedPattern(for:value)
            return answer.range(of:"(?<![\\p{L}\\p{N}])"+literal+"(?![\\p{L}\\p{N}])",options:.regularExpression) != nil
        }
        return mentions(previous) && !mentions(current)
    }
}
