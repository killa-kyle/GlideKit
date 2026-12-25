import AVFoundation

/// A session owns one output. Completion runs on the main actor. False indicates cancellation.
@MainActor public protocol GlideSpeechOutput: AnyObject {
    func speak(_ utterance: AVSpeechUtterance, completion: @escaping @MainActor (Bool) -> Void)
    func stop()
}

@MainActor public final class GlideSystemSpeechOutput: NSObject, GlideSpeechOutput, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var active: AVSpeechUtterance?
    private var completion: (@MainActor (Bool) -> Void)?

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    public func speak(_ utterance: AVSpeechUtterance, completion: @escaping @MainActor (Bool) -> Void) {
        stop()
        active = utterance
        self.completion = completion
        synthesizer.speak(utterance)
    }

    public func stop() {
        guard let active else { return }
        synthesizer.stopSpeaking(at: .immediate)
        finish(active, false)
    }

    private func finish(_ utterance: AVSpeechUtterance, _ completed: Bool) {
        guard active === utterance else { return }
        let callback = completion
        active = nil
        completion = nil
        callback?(completed)
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish(utterance, true) }
    }
    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish(utterance, false) }
    }
}
