import CoreMedia
import Foundation

/// Presentation times use the host clock. A timestamp at the resume
/// boundary, or equal to the last one, is accepted by the client.
struct FrameAdmission {
    private(set) var latest:CMTime?
    private(set) var closed = false
    mutating func close() {closed = true; latest = nil}
    mutating func accept(_ pts:CMTime,focus:CaptureFocus) -> Bool {
        guard !closed, pts.isNumeric, !focus.editing,
              focus.resume.map({pts >= $0}) ?? true,
              latest.map({pts >= $0}) ?? true else {return false}
        latest = pts
        return true
    }
}

public struct CaptureFocus {
    @MainActor public static var isEditing: Bool { shared.editing }
    @MainActor static var shared = CaptureFocus()
    private(set) var editing = false
    private(set) var resume:CMTime?
    mutating func change(_ focused:Bool,at time:CMTime) {
        guard editing != focused else {return}
        editing = focused
        if !focused {resume = time}
    }
    @MainActor public static func composing(_ focused:Bool) {
        shared.change(focused,at:CMClockGetTime(CMClockGetHostTimeClock()))
    }
}

/// One outstanding main-actor callback per stream. Replace queued pixels only
/// with a frame whose presentation timestamp is at least as recent.
final class LatestFrame<Pixel> {
    private let lock = NSLock()
    private var pending:(CMTime,Pixel)?
    private var closed = false

    func offer(_ pixel:Pixel,at time:CMTime) -> Bool {
        lock.lock()
        defer {lock.unlock()}
        guard !closed, time.isNumeric, pending.map({time >= $0.0}) ?? true else {return false}
        let schedule = pending == nil
        pending = (time,pixel)
        return schedule
    }
    func take() -> (CMTime,Pixel)? {
        lock.lock()
        defer {pending = nil;lock.unlock()}
        return pending
    }
    func close() {
        lock.lock()
        closed = true
        pending = nil
        lock.unlock()
    }
}
