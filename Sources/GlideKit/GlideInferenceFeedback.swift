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
        return Request(id:id,scene:scene,advice:advice)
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

    /// Intervals start at observation. A write to a socket proves transport
    /// submission only. A response does not establish what a model understood.
    public func record(_ phase:Phase, for source:Request, at time:ContinuousClock.Instant = .now) throws {
        try validate(source)
        guard let observed, time >= observed, emitted.insert(phase).inserted else {return}
        measure(phase,observed.duration(to:time))
    }
}
