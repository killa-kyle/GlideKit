import CoreMedia
import CoreGraphics
import Foundation

/// Accessibility bounds in window points, from the upper left. Coordinates
/// describe the observation and never authorize an event.
public struct GlideControlMap: Codable, Sendable, Equatable {
    public struct Control: Codable, Sendable, Equatable {
        public let number: Int
        public let action: String
        public let label: String
        public let bounds: CGRect

        public init?(number: Int, action: String, label: String, screenBounds: CGRect, window: CGRect) {
            let box = screenBounds.intersection(window)
            guard number > 0, !box.isEmpty, !box.isInfinite, !window.isInfinite else { return nil }
            self.number = number
            self.action = action
            self.label = label
            bounds = box.offsetBy(dx: -window.minX, dy: -window.minY)
        }
    }

    public let size: CGSize
    public let controls: [Control]

    public init(size: CGSize, controls: [Control]) {
        self.size = size
        self.controls = controls
    }

    /// Project using the actual encoded dimensions, including Retina downsampling.
    public func pixels(for control: Control, imageSize: CGSize) -> CGRect? {
        guard controls.contains(control), size.width > 0, size.height > 0,
              imageSize.width > 0, imageSize.height > 0 else { return nil }
        return control.bounds.applying(CGAffineTransform(scaleX:imageSize.width / size.width,
                                                        y:imageSize.height / size.height))
    }
}

/// Process-local observation. Only the host decides which bytes may leave the device.
public struct GlideScene: Sendable {
    public let revision: UUID
    public let sequence: UInt64
    public let captured: CMTime
    public let text: String
    public let map: GlideControlMap
    public let image: CGImage?
}

/// A live provider can encode frames for a video track. A request/response host
/// can pull latest instead. Implement cancellation before any irreversible send.
@MainActor public protocol GlideSceneTransport: AnyObject {
    func consume(_ scene: GlideScene) async throws
}

/// One channel per selected window. Bounded to one active and one pending scene.
@MainActor public final class GlideSceneStream {
    public private(set) var revision = UUID()
    public private(set) var latest: GlideScene?
    public private(set) var dropped = 0
    public private(set) var sequence: UInt64 = 0
    private var cutoff: CMTime?
    private var inspected: CMTime?

    /// Take a recent video sample once for a verified inspection. An AX-only
    /// update cannot authorize pixels from a previous publication.
    public func takeInspection(revision expected: UUID, after boundary: CMTime,
                               now: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) -> GlideScene? {
        guard !closed, expected == revision, let scene = latest, scene.revision == expected,
              scene.image != nil, boundary.isNumeric, now.isNumeric,
              scene.captured > boundary, scene.captured <= now,
              cutoff.map({scene.captured > $0}) ?? true,
              inspected.map({scene.captured > $0}) ?? true,
              CMTimeSubtract(now,scene.captured) <= CMTime(value:1,timescale:4) else {return nil}
        inspected = scene.captured
        return scene
    }

    private var worker: Task<Void, Never>?
    private var transport: (any GlideSceneTransport)?
    private var closed = false
    public var onFailure: ((Error) -> Void)?

    public init(transport: (any GlideSceneTransport)? = nil) { self.transport = transport }

    @discardableResult public func publish(revision: UUID, captured: CMTime, text: String,
                                           map: GlideControlMap, image: CGImage? = nil) -> Bool {
        guard !closed, revision == self.revision, captured.isNumeric,
              cutoff.map({ captured > $0 }) ?? true,
              latest.map({ captured > $0.captured }) ?? true else {
            dropped += 1
            return false
        }
        sequence += 1
        latest = GlideScene(revision:revision, sequence:sequence, captured:captured,
                            text:text, map:map, image:image)
        drain()
        return true
    }

    private func drain() {
        guard !closed, let transport, worker == nil, latest != nil else { return }
        let revision = self.revision
        worker = Task { [weak self] in
            defer {
                self?.worker = nil
                if self?.revision != revision { self?.drain() }
            }
            while !Task.isCancelled, let scene = self?.latest, scene.revision == revision {
                do { try await transport.consume(scene) }
                catch {
                    guard self?.revision == revision, !Task.isCancelled else { return }
                    self?.onFailure?(error)
                    return
                }
                guard self?.revision == revision else { return }
                if self?.latest?.sequence == scene.sequence {
                    return
                }
            }
        }
    }

    /// Fence all in-flight producers and reject frames at or before the boundary.
    public func invalidate(after time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        revision = UUID()
        if time.isNumeric, cutoff.map({ time > $0 }) ?? true { cutoff = time }
        latest = nil
        worker?.cancel()
    }

    public func close() {
        closed = true
        invalidate()
        transport = nil
        onFailure = nil
    }

    deinit { worker?.cancel() }
}

/// A screen update during execution. Unlike a planning frame it has no
/// dispatch token. Consumers can correlate pixels with the timeline by ID.
public struct GlideExecutionPreview:Sendable {
    public let id:UUID
    public let image:CGImage
    public let timing:GlideDeliveryTimeline.Frame
    /// Host-clock age of the actual dispatch at presentation, excluding
    /// time spent waiting for a frame, encoder or network consumer.
    public let dispatchElapsed:Duration?
}

extension GlideDeliveryTimeline {
    /// Convert a host-clock presentation timestamp to the timeline clock.
    /// Use one boundary per input lease. Never cache pixels in the ledger.
    public func preview(_ image:CGImage,presented:CMTime,after boundary:CMTime,
                        dispatchStart:CMTime? = nil) -> GlideExecutionPreview? {
        let now = ContinuousClock.now
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        guard boundary.isNumeric, presented.isNumeric, presented > boundary,
              presented <= host else {return nil}
        let elapsed:Duration?
        if let start = dispatchStart {
            guard start.isNumeric, start < presented else {return nil}
            let interval = CMTimeSubtract(presented,start).seconds
            guard interval.isFinite, interval >= 0 else {return nil}
            elapsed = .seconds(interval)
        } else {elapsed = nil}
        let age = CMTimeSubtract(host,presented).seconds
        guard age.isFinite, age >= 0, age <= 0.25 else {return nil}
        let captured = now.advanced(by:.seconds(-age))
        let frame = timing(at:captured,preview:true)
        let id = UUID()
        recordPreview(id,frame)
        return GlideExecutionPreview(id:id,image:image,timing:frame,dispatchElapsed:elapsed)
    }
}
