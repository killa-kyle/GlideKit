import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit

/// Local signal for reconsidering an in-flight visual decision. Never use a
/// match to authorize input. The host still verifies the final observation.
@MainActor public final class GlideVisualWatch {
    private struct Tiles:Sendable {
        let pixels:[UInt8]
        static let width = 512
        static let height = 320

        init?(_ jpeg:Data) {
            guard let source = CGImageSourceCreateWithData(jpeg as CFData,nil),
                  let image = CGImageSourceCreateImageAtIndex(source,0,nil) else {return nil}
            self.init(image)
        }

        init?(_ image:CGImage) {
            let w = Self.width, h = Self.height
            var bytes = [UInt8](repeating:0,count:w*h*4)
            guard bytes.withUnsafeMutableBytes({ buffer in
                guard let context = CGContext(data:buffer.baseAddress,width:w,height:h,bitsPerComponent:8,
                    bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {return false}
                context.interpolationQuality = .medium
                context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
                return true
            }) else {return nil}
            pixels = bytes
        }

        // Compare spatially separated clusters. Ignore small compression
        // differences, the top strip of window chrome and isolated blinks.
        func differs(_ other:Self) -> Bool {
            var changed = 0
            for y in stride(from:16,to:Self.height,by:8) {
                for x in stride(from:0,to:Self.width,by:8) {
                    var count = 0
                    for row in y..<(y+8) {
                        var i = (row*Self.width+x)*4
                        for _ in 0..<8 {
                            if abs(Int(pixels[i])-Int(other.pixels[i])) > 32 ||
                                abs(Int(pixels[i+1])-Int(other.pixels[i+1])) > 32 ||
                                abs(Int(pixels[i+2])-Int(other.pixels[i+2])) > 32 {count += 1}
                            i += 4
                        }
                    }
                    if count >= 5 {
                        changed += 1
                        if changed >= 4 {return true}
                    }
                }
            }
            return false
        }
    }

    private let baseline:Task<Tiles?,Never>
    private let valid:@MainActor () -> Bool
    private let confirm:@MainActor () async throws -> Data
    private let changed:@MainActor () -> Void
    private var checking:Task<Void,Never>?
    private var startup:Task<Void,Never>?
    private var stream:GlideWindowStream?
    private var pending:CGImage?
    private var streamAnchor:Tiles?
    private var closed = false

    public init(jpeg:Data,valid:@escaping @MainActor () -> Bool,
                confirm:@escaping @MainActor () async throws -> Data,
                changed:@escaping @MainActor () -> Void) {
        baseline = Task.detached(priority:.utility) {Tiles(jpeg)}
        self.valid = valid
        self.confirm = confirm
        self.changed = changed
    }

    /// Start a dedicated stream only for an already-authorized source.
    /// Hosts with an existing capture stream can call offer directly instead.
    public func start(_ source:SCWindow) {
        guard !closed, stream == nil, valid() else {return}
        let feed = GlideWindowStream()
        stream = feed
        feed.deliver = { [weak self] image,_ in self?.offer(image, checkInitial:true) }
        feed.failed = { [weak self] _ in self?.stop() }
        startup = Task { [weak self] in
            do {try await feed.start(source)}
            catch {self?.stop()}
        }
    }

    /// The first frame anchors this stream. Stream scaling and color conversion
    /// can differ from still capture. Only compare frames from the same path.
    /// The host still checks for changes preceding the first stream frame.
    public func offer(_ image:CGImage, checkInitial:Bool = false) {
        guard !closed else {return}
        guard valid() else {stop();return}
        if checking != nil {pending = image;return}
        checking = Task { [weak self] in
            guard let self else {return}
            defer {checking = nil}
            guard let reference = await baseline.value else {stop();return}
            var candidate:CGImage? = image
            while !closed, !Task.isCancelled, let next = candidate {
                defer {candidate = pending;pending = nil}
                let different: Bool
                if let anchor = streamAnchor {
                    different = await Task.detached(priority:.utility) {
                        Tiles(next).map(anchor.differs) == true
                    }.value
                } else {
                    streamAnchor = await Task.detached(priority:.utility) {Tiles(next)}.value
                    // A transition can finish before the first stream frame.
                    // Confirm via the original still path, never compare a
                    // differently scaled stream frame directly to a JPEG.
                    different = checkInitial
                }
                guard different else {continue}
                do {
                    try await Task.sleep(for:.milliseconds(100))
                    guard !closed, valid() else {stop();return}
                    let still = try await confirm()
                    let persistent = await Task.detached(priority:.utility) {
                        Tiles(still).map(reference.differs) == true
                    }.value
                    guard persistent, !closed, !Task.isCancelled, valid() else {continue}
                    changed()
                    stop()
                } catch {stop()}
            }
        }
    }

    /// Recheck a still during a decision when stream delivery may lag.
    /// A revoked, retired or unreadable surface is never evidence of equality.
    public func changedSinceCapture() async -> Bool? {
        guard !closed, valid(), let reference = await baseline.value,
              !closed, valid(), !Task.isCancelled, let jpeg = try? await confirm() else { return nil }
        let result = await Task.detached(priority: .utility) {
            Tiles(jpeg).map(reference.differs)
        }.value
        guard !closed, valid(), !Task.isCancelled else { return nil }
        return result
    }

    public func stop() {
        closed = true
        startup?.cancel()
        checking?.cancel()
        baseline.cancel()
        stream?.stop()
        stream = nil
        streamAnchor = nil
        pending = nil
    }
}
