import AppKit
import CoreImage
import ScreenCaptureKit
import os

/// A single approved window. Deliveries are coalesced on the main actor.
/// Keep callbacks short. Stop the stream on loss of consent or target identity.
public final class GlideWindowStream: NSObject, SCStreamOutput, SCStreamDelegate {
    public override init() {super.init()}
    private let queue = DispatchQueue(label: "glide.frames")
    private let context = CIContext()
    private let discard = OSAllocatedUnfairLock(initialState:false)
    @MainActor private var earliest:CMTime?
    private let pictures = GlidePictureFence()
    @MainActor private var recovery:Task<Void,Never>?
    @MainActor public func requireCapture(after time:CMTime,window:SCWindow) {
        requireCapture(after:time,window:window,delay:.milliseconds(350))
    }

    /// Arm a fallback for a quiet window without waiting on the input path.
    @MainActor public func requireCapture(after time:CMTime,window:SCWindow,delay:Duration) {
        guard window.windowID == sourceID, pictures.advance(after:time) else {return}
        recovery?.cancel()
        guard let source = stream else {return}
        // A static window can deliver only idle buffers after a no-op.
        // Take one new still if the stream has supplied no post-input frame.
        let deadline = ContinuousClock.now.advanced(by:InspectionTimeout.budget)
        recovery = Task { [weak self] in
            do {
                try await Task.sleep(for:max(.zero,delay))
                guard let self, self.stream === source, !CaptureFocus.shared.editing else {return}
                let filter = SCContentFilter(desktopIndependentWindow:window)
                let config = Self.configuration(window,filter:filter)
                let started = CMClockGetTime(CMClockGetHostTimeClock())
                guard let permit = self.pictures.reserve(started) else {return}
                let image = try await InspectionDeadline.run(until:deadline) {
                    try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
                }
                try Task.checkCancellation()
                guard self.stream === source, self.pictures.commit(permit),
                      self.admission.accept(started,focus:.shared) else {return}
                self.deliver(image,started)
            } catch {
                if !Task.isCancelled, let self, self.stream === source {
                    if error is InspectionTimeout {self.inspectionTimedOut()}
                    else {self.failed("Couldn’t refresh the selected window. Select it again.")}
                }
            }
        }
    }
    @MainActor public func resumeImages() {
        earliest = CMClockGetTime(CMClockGetHostTimeClock())
        discard.withLock { $0 = false }
    }
    @MainActor private var sourceID:CGWindowID?
    @MainActor private var stream: SCStream?
    private let queued = LatestFrame<(CGImage,GlidePictureFence.Permit)>()
    @MainActor private var admission = FrameAdmission()
    @MainActor public var deliver: @MainActor (CGImage,CMTime) -> Void = { _,_ in }
    @MainActor public var inspectionTimedOut: @MainActor () -> Void = {}
    @MainActor public var failed: @MainActor (String) -> Void = { _ in }
    public static func configuration(_ window:SCWindow,filter:SCContentFilter) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.ignoreShadowsSingleWindow = true
        let scale = min(CGFloat(filter.pointPixelScale), 1800 / max(1,window.frame.width))
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.showsCursor = false
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 12)
        return config
    }
    @MainActor public func start(_ window: SCWindow,warming:Bool = false) async throws {
        guard stream == nil, !admission.closed else {throw CancellationError()}
        discard.withLock { $0 = warming }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = Self.configuration(window,filter:filter)
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        sourceID = window.windowID
        stream = s
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            try Task.checkCancellation()
        } catch {
            stop()
            throw error
        }
        guard stream === s else {
            try? await s.stopCapture()
            throw CancellationError()
        }
    }
    @MainActor public func stop() {
        recovery?.cancel()
        recovery = nil
        pictures.stop()
        queued.close()
        admission.close()
        stream?.stopCapture(completionHandler:nil)
        stream = nil
    }
    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.stream === stream, !self.admission.closed else {return}
            self.recovery?.cancel()
            self.recovery = nil
            self.pictures.stop()
            self.queued.close()
            self.admission.close()
            self.stream = nil
            self.failed(error.localizedDescription)
        }
    }
    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !discard.withLock({ $0 }), sample.isValid, let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo:Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer else { return }
        let frame = CIImage(cvPixelBuffer: buffer)
        let pts = sample.presentationTimeStamp
        guard let permit = pictures.reserve(pts),
              let cg = context.createCGImage(frame, from: frame.extent),
              queued.offer((cg,permit),at:pts) else {return}
        Task { @MainActor [weak self] in
            guard let self, self.stream === stream, let (time,pair) = self.queued.take(),
                  self.pictures.commit(pair.1),
                  self.earliest.map({time >= $0}) ?? true,
                  self.admission.accept(time,focus:.shared) else {return}
            self.recovery?.cancel()
            self.recovery = nil
            self.deliver(pair.0,time)
        }
    }
}
