#if SWIFT_PACKAGE
import GlideHarness
#endif
import AVFoundation
@preconcurrency import Speech

public struct GlideSpeechError: LocalizedError {
    public let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// One capture can serve multiple isolated, on-device recognition turns. Only the returned text is final.
@MainActor public final class GlideSpeechInput {
    public nonisolated let interruption = GlideInterruption()

    /// Shared with streaming adapters. A VAD event alone has no authority to
    /// cancel desktop work. The caller owns the once-per-turn boundary.
    @discardableResult public func confirmSpeech(_ words:String) -> Bool {
        guard words.contains(where:{ $0.isLetter || $0.isNumber }) else { return false }
        interruption.interrupt()
        return true
    }
    private let audioDevice: any VoiceDevice
    private let recognition: any VoiceRecognition
    private var relay: VoiceBufferRelay?
    private var owner: UUID?
    public convenience init() { self.init(device:VoiceAudioDevice(), recognition:LocalVoiceRecognition()) }
    init(device:any VoiceDevice, recognition:any VoiceRecognition) {
        self.audioDevice = device
        self.recognition = recognition
    }
    private var stream:SFSpeechAudioBufferRecognitionRequest?
    private var transcript = ""
    private var failure: VoiceRecognitionFailure?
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
    private func endRequest(buffering: Bool) {
        events?.signal()
        events = nil
        relay?.detach(buffering:buffering, preservePrefix:transcript.isEmpty && !finished)
        stream?.endAudio()
        stream = nil
        recognition.cancel()
    }

    /// Invalidate callbacks and discard any queued input, but keep the tap
    /// alive during wake-word playback and the speaker drain interval.
    public func suspendRecognition() {
        owner = nil
        endRequest(buffering:false)
    }

    public func stop() {
        relay?.stop()
        relay = nil
        suspendRecognition()
        if let id = session.end() { audioDevice.stop(id:id) }
        interrupted = false
    }

    /// Only an owner that explicitly stops capture may opt into keepCapture.
    /// Single-shot dictation and fixture callers retain their original lifetime.
    public func hear(file:URL? = nil, continuous:Bool = false, keepCapture:Bool = false,
                     interruptOnSpeech:Bool = true, vocabulary:[String] = [], meter:@escaping (Double)->Void = {_ in},
                     onset:@escaping ()->Void = {}, ready:()->Void = {},
                     update:@escaping (String)->Void = {_ in}) async throws -> String {
        let persistent = continuous && keepCapture && file == nil
        if !persistent || owner != nil || interrupted { stop() }
        let token = UUID()
        owner = token
        var completed = false
        defer {
            if owner == token {
                owner = nil
                if !persistent || !completed { stop() }
            }
        }
        if file == nil, relay == nil {
            try await recognition.authorize()
            try Task.checkCancellation()
            guard owner == token else { throw CancellationError() }
            let id = session.begin()
            let feed = VoiceBufferRelay()
            relay = feed
            try await audioDevice.start(id:id, onBuffer:{ feed.push($0) }, onPCM:nil) { [weak self] in
                Task { @MainActor in
                    guard let self, self.session.accepts(id) else { return }
                    self.interrupted = true
                    self.events?.signal()
                }
            }
        }

        var retries = 0
        while true {
            try Task.checkCancellation()
            guard owner == token else { throw CancellationError() }
            if interrupted { throw GlideSpeechError("Microphone changed. Start voice again.") }
            do {
                let words = try await recognize(file:file, continuous:continuous, interruptOnSpeech:interruptOnSpeech, vocabulary:vocabulary,
                                                meter:meter, onset:onset, ready:ready, update:update)
                try Task.checkCancellation()
                guard owner == token else { throw CancellationError() }
                completed = true
                return words
            } catch let issue as VoiceRecognitionFailure {
                guard owner == token else { throw CancellationError() }
                if case .idle = issue, persistent, transcript.isEmpty {
                    completed = true
                    return ""
                }
                // Rotate only the recognition request. Stop interrupts backoff
                // via the listener task and the ownership check above.
                guard persistent, retries < 3 else {
                    if case .failed(let reason) = issue { throw GlideSpeechError(reason) }
                    throw GlideSpeechError("No speech detected.")
                }
                if !transcript.isEmpty {
                    // Never splice the tail of a failed command onto another.
                    update("")
                }
                retries += 1
                try await Task.sleep(for:.milliseconds(100 << (retries-1)))
            }
        }
    }

    private func recognize(file:URL?, continuous:Bool, interruptOnSpeech:Bool, vocabulary:[String], meter:@escaping (Double)->Void,
                           onset:@escaping ()->Void, ready:()->Void, update:@escaping (String)->Void) async throws -> String {
        let wake = TurnSignal()
        events = wake
        defer { if events === wake { endRequest(buffering:true) } }
        transcript = ""; failure = nil; finished = false
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.contextualStrings = vocabulary
        stream = request
        try recognition.start(request) { [weak self] text, final, issue in
            Task { @MainActor in
                guard let self, self.events === wake, !self.finished, self.failure == nil else { return }
                let trimmed = text?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
                let words = trimmed.contains(where:{ $0.isLetter || $0.isNumber }) ? trimmed : ""
                if !words.isEmpty, words != self.transcript {
                    if self.transcript.isEmpty { self.relay?.confirm() }
                    if continuous && interruptOnSpeech && self.transcript.isEmpty && self.confirmSpeech(words) { onset() }
                    guard self.events === wake else { return }
                    self.transcript = words
                    self.lastChange = .now
                    update(words)
                }
                guard self.events === wake else { return }
                if let issue { self.failure = issue }
                else if final {
                    self.transcript = words
                    self.finished = true
                }
                wake.signal()
            }
        }
        lastVoiced = nil
        let detector = SpeechOnset()
        let inspect: @Sendable (AVAudioPCMBuffer) -> Void = { [weak self] buffer in
            guard continuous else {return}
            _ = detector.detect(buffer)
            guard detector.publishLevel || detector.voiced else {return}
            let reading = detector.publishLevel ? detector.level : nil
            let activity = detector.voiced ? ContinuousClock.now : nil
            Task { @MainActor in
                guard let self, self.events === wake, self.stream != nil else {return}
                if let activity {self.lastVoiced = max(self.lastVoiced ?? activity,activity)}
                if let reading {meter(reading)}
            }
        }
        if let file {
            ready()
            let audio = try AVAudioFile(forReading:file)
            let format = audio.processingFormat
            let start = CACurrentMediaTime()
            while audio.framePosition < audio.length {
                try Task.checkCancellation()
                guard events === wake else {throw CancellationError()}
                if finished || failure != nil {break}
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
            guard events === wake else {throw CancellationError()}
            request.endAudio()
            stream = nil
            meter(0)
        } else {
            relay?.attach { buffer in
                inspect(buffer)
                request.append(buffer)
            }
            ready()
        }
        var deadline = ContinuousClock.now.advanced(by:.seconds(continuous ? 45:14))
        while true {
            try Task.checkCancellation()
            guard events === wake else {throw CancellationError()}
            if interrupted {throw GlideSpeechError("Microphone changed. Start voice again.")}
            if let failure { throw failure }
            if finished { return transcript }
            if ContinuousClock.now >= deadline {break}
            var next = deadline
            if file == nil && stream != nil && !transcript.isEmpty {
                let end = endpoint(continuous:continuous)
                if ContinuousClock.now >= end {
                    relay?.detach(buffering:true)
                    request.endAudio()
                    stream = nil
                    meter(0)
                    deadline = .now.advanced(by:.seconds(2))
                    next = deadline
                } else {next = min(next,end)}
            }
            try await wake.wait(until:next)
        }
        if continuous && file == nil && transcript.isEmpty {return ""}
        throw VoiceRecognitionFailure.failed("No final transcript. Try again.")
    }
}

// Acoustic activity drives the meter and endpoint only. Recognized words
// confirm interruption. Only a final result may start a task.
public final class SpeechOnset {
    public init() {}
    private let envelope = SpeechEnvelope()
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
        fired = voiced
        return fired
    }
}

extension GlideSpeechInput {
    /// Start during playback and cancel on completion. Never forwards speech as a command.
    public func listenForInterruption(phrase: String = "Hey Glide", file: URL? = nil, keepCapture:Bool = false,
                                      interrupt: @escaping @MainActor () -> Void) async throws {
        let wake = GlideWakePhrase(phrase)
        var triggered = false
        func check(_ words: String) {
            guard !triggered, !Task.isCancelled, wake.matches(words) else { return }
            triggered = true
            interrupt()
            if keepCapture { suspendRecognition() } else { stop() }
        }
        repeat {
            try Task.checkCancellation()
            do {
                let final = try await hear(file:file, continuous:true, keepCapture:keepCapture, interruptOnSpeech:false, vocabulary:[phrase], update:check)
                check(final)
            } catch {
                if !triggered { throw error }
            }
        } while !triggered && file == nil
    }
}
