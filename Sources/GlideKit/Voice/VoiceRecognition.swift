@preconcurrency import AVFoundation
@preconcurrency import Speech

/// Distinguish a routine no-speech rollover from an unavailable service.
/// A partial transcript is never promoted to a command on error.
enum VoiceRecognitionFailure: Error {
    case idle
    case failed(String)

    init(_ error: Error) {
        let issue = error as NSError
        if issue.domain == "kAFAssistantErrorDomain" && issue.code == 1110 {
            self = .idle
        } else {
            self = .failed(error.localizedDescription)
        }
    }
}

@MainActor protocol VoiceRecognition {
    func authorize() async throws
    func start(_ request: SFSpeechAudioBufferRecognitionRequest,
               result: @escaping @Sendable (String?, Bool, VoiceRecognitionFailure?) -> Void) throws
    func cancel()
}

@MainActor final class LocalVoiceRecognition: VoiceRecognition {
    private var task: SFSpeechRecognitionTask?
    func authorize() async throws {
        guard await AVCaptureDevice.requestAccess(for:.audio) else {
            throw GlideSpeechError("Microphone permission needed.")
        }
        try Task.checkCancellation()
        let ok = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning:$0 == .authorized) }
        }
        guard ok else { throw GlideSpeechError("Speech Recognition permission needed.") }
    }

    func start(_ request: SFSpeechAudioBufferRecognitionRequest,
               result: @escaping @Sendable (String?, Bool, VoiceRecognitionFailure?) -> Void) throws {
        guard let recognizer = SFSpeechRecognizer(locale:Locale(identifier:"en-US")),
              recognizer.supportsOnDeviceRecognition else {
            throw GlideSpeechError("Install on-device US English dictation to use voice.")
        }
        guard recognizer.isAvailable else {
            throw VoiceRecognitionFailure.failed("On-device recognition is unavailable.")
        }
        task = recognizer.recognitionTask(with:request) { response, error in
            result(response?.bestTranscription.formattedString, response?.isFinal == true,
                   error.map(VoiceRecognitionFailure.init))
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

protocol VoiceDevice: Sendable {
    @MainActor func start(id: UUID, onBuffer: VoiceBufferRelay.Consumer?,
                          onPCM: (@Sendable (Data) -> Void)?,
                          onConfigurationChange: @escaping @Sendable () -> Void) async throws
    func stop(id: UUID)
}

extension VoiceAudioDevice: VoiceDevice {}
