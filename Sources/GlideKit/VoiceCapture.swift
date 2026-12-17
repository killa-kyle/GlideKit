@preconcurrency import AVFoundation
@preconcurrency import Speech
import Foundation

enum RealtimeReceiveOwnership {
    @MainActor
    static func receive<Value>(read: () async throws -> Value, stillCurrent: () -> Bool) async throws -> Value? {
        let value = try await read()
        guard !Task.isCancelled, stillCurrent() else { return nil }
        return value
    }
}

struct VoiceCaptureSessionState {
    private(set) var activeID: UUID?
    mutating func begin() -> UUID {
        let id = UUID()
        activeID = id
        return id
    }
    func accepts(_ id: UUID) -> Bool { activeID == id }
    @discardableResult mutating func end() -> UUID? {
        defer { activeID = nil }
        return activeID
    }
}

/// All engine graph operations run on this queue, including stop and tap removal.
/// No mutable AVAudioEngine is shared with MainActor or a detached task.
final class VoiceAudioPreparationQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Glide.voice.audio", qos: .userInitiated)
    // Enqueue startup before a main-actor stop can enqueue teardown.
    @MainActor func run<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try operation()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    func enqueue(_ operation: @escaping @Sendable () -> Void) { queue.async(execute: operation) }
}

final class VoiceAudioDevice: @unchecked Sendable {
    private let preparation = VoiceAudioPreparationQueue()
    private let deliveryLock = NSLock()
    private var deliveringID: UUID?
    private var cancelled: Set<UUID> = []
    // Only preparation's serial queue accesses engine and observer.
    private var engine: AVAudioEngine?
    private var engineID: UUID?
    private var observer: NSObjectProtocol?

    @MainActor func start(
        id: UUID,
        request: SFSpeechAudioBufferRecognitionRequest?,
        onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)? = nil,
        onPCM: (@Sendable (Data) -> Void)? = nil,
        onConfigurationChange: @escaping @Sendable () -> Void
    ) async throws {
        try await preparation.run { [self] in
            self.deliveryLock.lock()
            let wasCancelled = self.cancelled.contains(id)
            if !wasCancelled { self.deliveringID = id }
            self.deliveryLock.unlock()
            guard !wasCancelled else { throw CancellationError() }
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
                throw GlideSpeechError("No microphone input is available.")
            }
            self.engine = engine
            self.engineID = id
            self.observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
                if self.endDelivery(id) { onConfigurationChange() }
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [weak self] buffer, _ in
                guard self?.allowsDelivery(id) == true else { return }
                if let request { onBuffer?(buffer); request.append(buffer) }
                else if let pcm = Self.pcm16Mono24k(from:buffer) {onPCM?(pcm)}
            }
            engine.prepare()
            do { try engine.start() }
            catch { self.cleanUp(id); throw error }
        }
    }

    func stop(id: UUID) {
        deliveryLock.lock()
        cancelled.insert(id)
        if deliveringID == id { deliveringID = nil }
        deliveryLock.unlock()
        preparation.enqueue {
            self.cleanUp(id)
            self.deliveryLock.lock()
            self.cancelled.remove(id)
            self.deliveryLock.unlock()
        }
    }

    private func endDelivery(_ id: UUID) -> Bool {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        guard deliveringID == id, !cancelled.contains(id) else { return false }
        deliveringID = nil
        return true
    }

    private func allowsDelivery(_ id: UUID) -> Bool {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        return deliveringID == id && !cancelled.contains(id)
    }

    private func cleanUp(_ id: UUID) {
        guard engineID == id, let engine else { return }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        self.engine = nil
        engineID = nil
    }
    nonisolated static func pcm16Mono24k(from buffer: AVAudioPCMBuffer) -> Data? {
        let sourceRate = buffer.format.sampleRate
        guard sourceRate > 0, buffer.frameLength > 0,
              let channel = buffer.floatChannelData?[0] else { return nil }
        let outputCount = max(1, Int(Double(buffer.frameLength) * 24_000 / sourceRate))
        var output = [Int16]()
        output.reserveCapacity(outputCount)
        for index in 0..<outputCount {
            let sourceIndex = min(Int(buffer.frameLength) - 1, Int(Double(index) * sourceRate / 24_000))
            let sample = max(-1, min(1, channel[sourceIndex]))
            output.append(Int16(sample * Float(Int16.max)).littleEndian)
        }
        return output.withUnsafeBytes { Data($0) }
    }

}
