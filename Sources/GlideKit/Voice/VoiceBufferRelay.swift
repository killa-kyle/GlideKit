@preconcurrency import AVFoundation
import Foundation

/// One per microphone lifetime. Keep a short prefix until the first word, then
/// buffer only samples crossing a recognition gap. No already-consumed command can be replayed into a later turn.
final class VoiceBufferRelay: @unchecked Sendable {
    typealias Consumer = @Sendable (AVAudioPCMBuffer) -> Void
    private let lock = NSLock()
    private var consumer: Consumer?
    private var pending: [AVAudioPCMBuffer] = []
    private var frames = 0
    private var accepting = true
    private var confirmed = false
    private var stopped = false

    func push(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard accepting, !stopped else { return }
            consumer?(buffer)
            guard !confirmed else { return }
            let seconds = consumer == nil ? 2.0 : 0.3
            let limit = Int(buffer.format.sampleRate * seconds)
            let count = Int(buffer.frameLength)
            guard count > 0, count <= limit else { return }
            if let first = pending.first, first.format != buffer.format { clear() }
            while frames + count > limit, !pending.isEmpty {
                frames -= Int(pending.removeFirst().frameLength)
            }
            // Tap memory can be reused as soon as this callback returns.
            guard let copy = AVAudioPCMBuffer(pcmFormat:buffer.format, frameCapacity:buffer.frameLength) else { return }
            copy.frameLength = buffer.frameLength
            let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for (src,dst) in zip(source,target) {
                guard let from = src.mData, let to = dst.mData, src.mDataByteSize <= dst.mDataByteSize else { return }
                to.copyMemory(from:from, byteCount:Int(src.mDataByteSize))
            }
            frames += count
            pending.append(copy)
        }
    }

    func confirm() {
        lock.withLock {
            guard consumer != nil else { return }
            confirmed = true
            clear()
        }
    }

    func attach(_ next: @escaping Consumer) {
        lock.withLock {
            guard !stopped else { return }
            accepting = true
            confirmed = false
            for buffer in pending { next(buffer) }
            clear()
            consumer = next
        }
    }

    /// During synthesis and its echo guard, discard instead of buffering.
    func detach(buffering: Bool, preservePrefix: Bool = false) {
        lock.withLock {
            if !buffering || (consumer != nil && !preservePrefix) { clear() }
            consumer = nil
            confirmed = false
            accepting = buffering
        }
    }

    func stop() {
        lock.withLock {
            stopped = true
            consumer = nil
            clear()
        }
    }

    private func clear() {
        pending.removeAll(keepingCapacity:true)
        frames = 0
    }
}
