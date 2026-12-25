#if SWIFT_PACKAGE
import GlideHarness
#endif
import AVFoundation
import Combine

// Observe the meter separately so audio frames never invalidate the task or composer.
@MainActor public final class GlideVoiceMeter:ObservableObject {
    @Published public private(set) var value = 0.0
    func set(_ reading:Double) {
        let next = (reading * 32).rounded() / 32
        if next != value { value = next }
    }
}

/// Voice has its own lifetime. Ending a task doesn't end the conversation.
@MainActor public final class GlideVoiceSession:ObservableObject {
    @Published public private(set) var enabled = false
    @Published public private(set) var phase = ""
    @Published public private(set) var caption = ""
    private var realtime:GlideRealtimeSpeechInput?
    public var speakingText:String? { playback?.speechString }
    public var speaking:Bool { playback != nil }
    public let meter = GlideVoiceMeter()
    public var vocabulary:(()->[String])?
    private let input = GlideSpeechInput()
    public var interruption:GlideInterruption {input.interruption}
    private let speaker: any GlideSpeechOutput
    private var playback:AVSpeechUtterance?
    private var listener:Task<Void,Never>?
    private var epoch = UUID()
    public var audioSource: ((Bool) async throws -> URL)?
    public private(set) var spokenInterruptions = 0
    private var replay:[URL]?
    public private(set) var replies = 0
    public var hypothesis:((String)->Void)?
    public var speechStarted:(()->Void)?
    public var speechEnded:(()->Void)?
    private var detecting = false
    private var speakerDrain:ContinuousClock.Instant?

    private func onset() {
        guard !detecting else {return}
        detecting = true
        speechStarted?()
    }

    private func clearSpeech() {
        detecting = false
        caption = ""
        speechEnded?()
    }

    public var clarification:((String)->Void)?
    // Apple Speech can split "uncheck" into "on check". Never infer the
    // direction from the previous command or silently repair a transcript.
    public static func uncertainCheckbox(_ words:String) -> Bool {
        let command = #"(?<!click )(?<!tap )\b(?:on|un)\s+check(?:ed)?\s+(?:[\p{L}\d]+\s+){0,5}(?:checkbox|box)\b"#
        let state = #"\b(?:checkbox|check\s+box)\s+(?:on|un)\s+checked\b"#
        return words.range(of:command+"|"+state,options:[.regularExpression,.caseInsensitive]) != nil
    }

    public var receive:((String)->Void)?
    public var failed:((String)->Void)?

    public let wakePhrase: String
    private let readReplies: () -> Bool

    public init(wakePhrase: String = "Hey Glide", output: (any GlideSpeechOutput)? = nil,
                readReplies: @escaping () -> Bool = { true }) {
        self.wakePhrase = wakePhrase
        self.readReplies = readReplies
        self.speaker = output ?? GlideSystemSpeechOutput()
    }

    public func start(files:[URL]? = nil) {
        guard !enabled else {return}
        replay = files
        replies = 0
        spokenInterruptions = 0
        enabled = true
        listen()
    }

    public func startOpenAI(key:String) {
        guard !enabled else {return}
        let client = GlideRealtimeSpeechInput(wakePhrase:wakePhrase)
        realtime = client
        enabled = true
        phase = "Connecting to OpenAI…"
        client.connected = { [weak self] in self?.phase = "Listening · OpenAI" }
        client.failure = { [weak self] message in
            self?.stop()
            self?.failed?(message)
        }
        client.output = { [weak self] value in
            guard let self, self.enabled else {return}
            switch value {
            case .started, .empty: self.clearSpeech()
            case .caption(let words):
                if !self.detecting, self.input.confirmSpeech(words) { self.onset() }
                self.caption = words
                if self.detecting { self.hypothesis?(words) }
            case .interrupt: self.interrupt()
            case .request(let words):
                if !self.detecting, self.input.confirmSpeech(words) { self.onset() }
                self.detecting = false
                self.caption = ""
                self.receive?(words)
            }
        }
        client.start(key:key)
    }

    public func interrupt() {
        guard speaking else {return}
        restart()
    }

    private func pause() {
        epoch = UUID()
        listener?.cancel()
        listener = nil
        if enabled { input.suspendRecognition() } else { input.stop() }
        meter.set(0)
        if playback != nil {speakerDrain = .now.advanced(by:.milliseconds(200))}
        playback = nil
        speaker.stop()
        clearSpeech()
    }

    public func stop() {
        enabled = false
        realtime?.stop()
        realtime = nil
        pause()
        replay = nil
        phase = ""
    }

    public func restart() {
        guard enabled else { return }
        pause()
        listen()
    }

    private func listen() {
        guard enabled else {return}
        let id = UUID()
        epoch = id
        if let realtime {
            realtime.playback(false)
            guard realtime.ready else {return}
            phase = "Resuming · OpenAI"
            listener = Task { [weak self] in
                // Wait for the echo guard and the VAD prefix padding to clear.
                try? await Task.sleep(for:.milliseconds(1000))
                guard let self, self.epoch == id, !Task.isCancelled else {return}
                self.phase = "Listening · OpenAI"
            }
            return
        }
        if phase != "Listening" { phase = "Starting voice…" }
        listener = Task { [weak self] in
            guard let self, self.epoch == id else {return}
            do {
                // Leave time for the speaker to drain before reopening the microphone.
                if let until = self.speakerDrain {
                    try await Task.sleep(until:until,clock:.continuous)
                    self.speakerDrain = nil
                }
                try Task.checkCancellation()
                if self.replay?.isEmpty == true {
                    self.stop()
                    self.failed?("Voice replay ended without a stop command.")
                    return
                }
                let file = try await self.audioSource?(false) ?? self.replay?.first
                try Task.checkCancellation()
                guard self.epoch == id else {return}
                guard let words = try await RealtimeReceiveOwnership.receive(read: {
                    try await self.input.hear(file:file, continuous:true, keepCapture:true, vocabulary:["Stop listening","New conversation","What was that again","checkbox","checked","unchecked","check the","uncheck the"] + (self.vocabulary?() ?? []), meter:{ [weak self] level in
                        if self?.epoch == id {self?.meter.set(level)}
                    }, onset:{
                        if self.epoch == id {self.onset()}
                    }, ready:{
                        if self.epoch == id {self.phase = "Listening"}
                    }) { words in
                        guard self.epoch == id else {return}
                        if words.isEmpty { self.clearSpeech(); return }
                        self.caption = words
                        self.hypothesis?(words)
                    }
                }, stillCurrent: {self.enabled && self.epoch == id}) else {return}
                self.listener = nil
                self.meter.set(0)
                self.caption = ""
                if file != nil { self.replay?.removeFirst() }
                guard !words.isEmpty else {self.clearSpeech();self.listen();return}
                self.detecting = false
                if Self.uncertainCheckbox(words) {
                    let prompt = "Checked or unchecked? Please repeat the full request."
                    self.clarification?(prompt)
                    self.say(prompt)
                    if self.enabled && self.epoch == id { self.listen() }
                    return
                }
                self.receive?(words)
                if self.enabled && self.epoch == id {self.listen()}
            } catch {
                guard self.epoch == id, !Task.isCancelled else {return}
                self.stop()
                self.failed?((error as? GlideSpeechError)?.errorDescription ?? (error as? LocalizedError)?.errorDescription ?? "Voice stopped. Check the microphone and try again.")
            }
        }
    }

    public func say(_ text:String) {
        guard readReplies(), enabled, !text.isEmpty else {return}
        pause()
        realtime?.playback(true)
        phase = realtime == nil ? "Speaking" : "Speaking · Say “\(wakePhrase)”"
        let utterance = AVSpeechUtterance(string:String(text.prefix(320)))
        utterance.voice = AVSpeechSynthesisVoice(language:"en-US")
        if replay != nil || audioSource != nil {utterance.volume = 0}
        playback = utterance
        speaker.speak(utterance) { [weak self] completed in
            guard let self, self.enabled, self.playback === utterance else { return }
            self.listener?.cancel()
            self.input.suspendRecognition()
            self.speakerDrain = .now.advanced(by:.milliseconds(200))
            self.playback = nil
            if completed { self.replies += 1 }
            self.listen()
        }
        guard playback === utterance else { return }
        guard realtime == nil, replay == nil, !GlideWakePhrase(wakePhrase).matches(utterance.speechString) else {return}
        let id = epoch
        listener = Task { [weak self] in
            guard let self, self.epoch == id else {return}
            do {
                let file = try await self.audioSource?(true)
                guard self.epoch == id, self.playback === utterance else {return}
                try await self.input.listenForInterruption(phrase:self.wakePhrase, file:file, keepCapture:true) { [weak self] in
                    guard let self, self.epoch == id, self.playback === utterance else {return}
                    self.spokenInterruptions += 1
                    self.interrupt()
                }
            } catch {
                if self.epoch == id {self.phase = "Speaking · Tap Interrupt"}
            }
        }
    }
}
