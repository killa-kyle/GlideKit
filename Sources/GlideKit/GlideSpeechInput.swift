import AVFoundation
import Speech

public struct GlideSpeechError: LocalizedError {
    public let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// A single cancellable, on-device recognition session. Only the returned text is final.
@MainActor public final class GlideSpeechInput {
    public nonisolated let interruption = GlideInterruption()
    public init() {}
    private let audioDevice = VoiceAudioDevice()
    private var recognition: SFSpeechRecognitionTask?
    private var stream:SFSpeechAudioBufferRecognitionRequest?
    private var transcript = ""
    private var failure = ""
    private var finished = false
    private var lastChange = ContinuousClock.now
    private var lastVoiced: ContinuousClock.Instant?

    // A recognizer can hold a partial result while the speaker continues.
    // Keep the existing quiet deadline unless recent speech extends it.
    static func endpoint(change:ContinuousClock.Instant, voiced:ContinuousClock.Instant?, continuous:Bool) -> ContinuousClock.Instant {
        // Background speech alone cannot extend a stalled partial beyond the dictation timeout.
        let limit = change.advanced(by:.milliseconds(1300))
        guard continuous else {return limit}
        let stable = change.advanced(by:.milliseconds(850))
        guard let voiced else {return stable}
        return min(limit, max(stable, voiced.advanced(by:.milliseconds(450))))
    }

    private func endpoint(continuous:Bool) -> ContinuousClock.Instant {
        Self.endpoint(change:lastChange,voiced:lastVoiced,continuous:continuous)
    }
    private var events:TurnSignal?
    private var session = VoiceCaptureSessionState()
    private var interrupted = false
    private var onsetTime:ContinuousClock.Instant?

    public func stop() {
        events?.signal()
        events = nil
        if let id = session.end() { audioDevice.stop(id:id) }
        stream?.endAudio()
        stream = nil
        recognition?.cancel()
        recognition = nil
    }
    public func hear(file:URL? = nil, continuous:Bool = false, vocabulary:[String] = [], meter:@escaping (Double)->Void = {_ in}, onset:@escaping ()->Void = {}, ready:()->Void = {}, update:@escaping (String)->Void = {_ in}) async throws -> String {
        stop()
        let id = session.begin()
        let wake = TurnSignal()
        events = wake
        defer { if session.accepts(id) { stop() } }
        guard let recognizer = SFSpeechRecognizer(locale:Locale(identifier:"en-US")),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            throw GlideSpeechError("Install on-device US English dictation to use voice.")
        }
        if file == nil {
            guard await AVCaptureDevice.requestAccess(for:.audio) else {throw GlideSpeechError("Microphone permission needed.")}
            try Task.checkCancellation()
            guard session.accepts(id) else {throw CancellationError()}
            let ok = await withCheckedContinuation { c in
                SFSpeechRecognizer.requestAuthorization { c.resume(returning:$0 == .authorized) }
            }
            guard ok else {throw GlideSpeechError("Speech Recognition permission needed.")}
        }
        try Task.checkCancellation()
        guard session.accepts(id) else {throw CancellationError()}
        transcript = ""; failure = ""; finished = false; interrupted = false
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.contextualStrings = vocabulary
        stream = request
        recognition = recognizer.recognitionTask(with:request) { [weak self] result,error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let issue = error?.localizedDescription
            Task { @MainActor in
                guard let self, self.session.accepts(id) else {return}
                if let text, !text.isEmpty, text != self.transcript {
                    self.transcript = text
                    self.lastChange = .now
                    update(text)
                }
                if final { self.finished = true }
                if let issue { self.failure = issue }
                wake.signal()
            }
        }
        onsetTime = nil
        lastVoiced = nil
        let barrier = interruption
        let detector = SpeechOnset()
        let inspect: @Sendable (AVAudioPCMBuffer) -> Void = { [weak self] buffer in
            guard continuous else {return}
            let started = detector.detect(buffer)
            if started {barrier.interrupt()}
            guard started || detector.publishLevel || detector.voiced else {return}
            let reading = started || detector.publishLevel ? detector.level : nil
            let activity = detector.voiced ? ContinuousClock.now : nil
            Task { @MainActor in
                guard let self, self.session.accepts(id), self.stream != nil else {return}
                if let activity {self.lastVoiced = max(self.lastVoiced ?? activity,activity)}
                if let reading {meter(reading)}
                guard started else {return}
                self.onsetTime = .now
                wake.signal()
                onset()
            }
        }
        if let file {
            ready()
            let audio = try AVAudioFile(forReading:file)
            let format = audio.processingFormat
            let start = CACurrentMediaTime()
            while audio.framePosition < audio.length {
                try Task.checkCancellation()
                guard session.accepts(id) else {throw CancellationError()}
                if finished || !failure.isEmpty {break}
                if continuous && !transcript.isEmpty && ContinuousClock.now >= endpoint(continuous:true) {break}
                guard let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:2048) else {throw GlideSpeechError("Audio error")}
                try audio.read(into:buffer)
                guard buffer.frameLength > 0 else { break }
                inspect(buffer)
                request.append(buffer)
                let wait = Double(audio.framePosition)/format.sampleRate-(CACurrentMediaTime()-start)
                if wait > 0 {try await Task.sleep(for:.seconds(wait))}
            }
            try Task.checkCancellation()
            guard session.accepts(id) else {throw CancellationError()}
            request.endAudio()
            stream = nil
            meter(0)
        } else {
            try await audioDevice.start(id:id, request:request,onBuffer:inspect) { [weak self] in
                Task { @MainActor in
                    guard let self, self.session.accepts(id), self.stream != nil else {return}
                    self.interrupted = true
                    wake.signal()
                }
            }
            try Task.checkCancellation()
            guard session.accepts(id) else {throw CancellationError()}
            ready()
        }
        let deadline = ContinuousClock.now.advanced(by:.seconds(continuous ? 45:14))
        while true {
            try Task.checkCancellation()
            guard session.accepts(id) else {throw CancellationError()}
            if interrupted {throw GlideSpeechError("Microphone changed. Start voice again.")}
            if finished { return transcript }
            if ContinuousClock.now >= deadline {break}
            // Release a review after a noise-only onset. Never restart a
            // canceled action or dispatch a partial transcript.
            var next = deadline
            if file == nil, transcript.isEmpty, let onsetTime {
                next = min(next,onsetTime.advanced(by:.seconds(3)))
                if ContinuousClock.now >= next {return ""}
            }
            if continuous && file == nil && transcript.isEmpty && failure == "No speech detected" {return ""}
            if !failure.isEmpty { throw GlideSpeechError(failure) }
            if file == nil && stream != nil && !transcript.isEmpty {
                let end = endpoint(continuous:continuous)
                if ContinuousClock.now >= end {
                    audioDevice.stop(id:id); request.endAudio(); stream = nil; meter(0)
                } else {next = min(next,end)}
            }
            try await wake.wait(until:next)
        }
        if continuous && file == nil && transcript.isEmpty {return ""}
        throw GlideSpeechError("No final transcript. Try again.")
    }
}

// One detector per serial tap (or fixture reader). Energy can stop pending
// automation early, but only a final recognition result can start a task.
public final class SpeechOnset {
    public init() {}
    private let envelope = SpeechEnvelope()
    private var seconds = 0.0
    private var fired = false
    private var elapsed = 0.0
    public private(set) var voiced = false
    public private(set) var publishLevel = false
    public var level:Double { envelope.meter }

    public func detect(_ buffer:AVAudioPCMBuffer) -> Bool {
        publishLevel = false
        voiced = false
        guard let samples = buffer.floatChannelData?[0] else {return false}
        let count = Int(buffer.frameLength)
        let stride = buffer.stride
        voiced = envelope.consume(samples,count:count,sampleRate:buffer.format.sampleRate,stride:stride)
        elapsed += Double(count) / buffer.format.sampleRate
        if elapsed >= 1.0 / 30 {
            publishLevel = true
            elapsed = 0
        }
        guard !fired else {return false}
        var energy:Float = 0
        for index in 0..<count {energy += samples[index*stride]*samples[index*stride]}
        seconds = energy > Float(count)*0.0004 ? seconds+Double(count)/buffer.format.sampleRate : 0
        fired = seconds >= 0.06 || voiced
        return fired
    }
}

extension GlideSpeechInput {
    /// Start during playback and cancel on completion. Never forwards speech as a command.
    public func listenForInterruption(phrase: String = "Hey Glide", file: URL? = nil,
                                      interrupt: @escaping @MainActor () -> Void) async throws {
        let wake = GlideWakePhrase(phrase)
        var triggered = false
        func check(_ words: String) {
            guard !triggered, !Task.isCancelled, wake.matches(words) else { return }
            triggered = true
            interrupt()
            stop()
        }
        repeat {
            try Task.checkCancellation()
            do {
                let final = try await hear(file:file, continuous:true, vocabulary:[phrase], update:check)
                check(final)
            } catch {
                if !triggered { throw error }
            }
        } while !triggered && file == nil
    }
}
