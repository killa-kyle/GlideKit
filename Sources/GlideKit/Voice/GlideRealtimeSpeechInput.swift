import AVFoundation
import Foundation

// OpenAI transcription can finish out of order. Only accept the latest speech
// start, once. Compare audio timestamps too, since network delay can span a reply.
public struct RealtimeTurns {
    public init(wakePhrase: String = "Hey Glide") { self.wakePhrase = wakePhrase }
    private let wakePhrase: String
    private static func normalize(_ text: String) -> String {
        text.lowercased().trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of:",",with:"")
    }
    public enum Output:Equatable {
        case started, empty, caption(String), request(String), interrupt
    }
    private var current:String?
    private var partial = ""
    private var blocked = false
    private var speaking = false
    private var through = -1
    private var latest = -1

    public mutating func playback(_ active:Bool, at milliseconds:Int) {
        current = nil
        speaking = active
        through = milliseconds + 650
    }

    public mutating func consume(_ event:[String:Any]) -> Output? {
        guard let id = event["item_id"] as? String, !id.isEmpty else {return nil}
        let type = event["type"] as? String
        if type == "input_audio_buffer.speech_started" {
            guard let start = event["audio_start_ms"] as? Int, start > latest else {return nil}
            latest = start
            current = id
            partial = ""
            blocked = speaking || start <= through
            return blocked ? nil : .started
        }
        guard current == id else {return nil}
        if type == "conversation.item.input_audio_transcription.delta", !blocked,
           let delta = event["delta"] as? String {
            partial = String((partial+delta).suffix(700))
            return .caption(partial)
        }
        guard type == "conversation.item.input_audio_transcription.completed" else {return nil}
        current = nil
        let text = (event["transcript"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        if blocked {
            let words = Self.normalize(text)
            return speaking && !words.isEmpty && words == Self.normalize(wakePhrase) ? .interrupt : nil
        }
        return text.isEmpty ? .empty : .request(text)
    }
}

// Include queued microphone samples when fencing off speaker output. Time
// measured at socket send can lag behind playback on slow connections.
private final class CaptureClock: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    public func add(_ count:Int) {lock.withLock {bytes += count}}
    var milliseconds:Int {lock.withLock {bytes/48}}
}

@MainActor public final class GlideRealtimeSpeechInput {
    private let device = VoiceAudioDevice()
    private var capture = VoiceCaptureSessionState()
    private var socket:URLSessionWebSocketTask?
    private var session:URLSession?
    private var sender:Task<Void,Never>?
    private var reader:Task<Void,Never>?
    private var timeout:Task<Void,Never>?
    private let wakePhrase: String
    public init(wakePhrase: String = "Hey Glide") { self.wakePhrase = wakePhrase }
    private var turns = RealtimeTurns()
    private var clock = CaptureClock()
    public private(set) var ready = false
    public var connected:(()->Void)?
    public var output:((RealtimeTurns.Output)->Void)?
    public var failure:((String)->Void)?

    public static var configuration:[String:Any] {
        let input:[String:Any] = [
            "format":["type":"audio/pcm","rate":24000],
            "transcription":["model":"gpt-4o-mini-transcribe","language":"en"],
            "turn_detection":["type":"server_vad","prefix_padding_ms":300,"silence_duration_ms":500]
        ]
        return ["type":"session.update","session":["type":"transcription","audio":["input":input]]]
    }

    public func playback(_ active:Bool) { turns.playback(active,at:clock.milliseconds) }

    public func stop() {
        if let id = capture.end() {device.stop(id:id)}
        sender?.cancel()
        reader?.cancel()
        timeout?.cancel()
        socket?.cancel(with:.goingAway,reason:nil)
        session?.invalidateAndCancel()
        session = nil
        socket = nil
        ready = false
    }

    private func fail(_ id:UUID,_ message:String) {
        guard capture.accepts(id) else {return}
        stop()
        failure?(message)
    }

    // A supplied fixture can only feed synthetic PCM and never opens a microphone.
    public func start(key:String,fixture:Data? = nil) {
        stop()
        let id = capture.begin()
        turns = RealtimeTurns(wakePhrase: wakePhrase)
        clock = CaptureClock()
        reader = Task {
            do {
                if fixture == nil {
                    guard await AVCaptureDevice.requestAccess(for:.audio) else {throw GlideSpeechError("Microphone permission needed.")}
                }
                guard capture.accepts(id) else {return}
                var request = URLRequest(url:URL(string:"wss://api.openai.com/v1/realtime?intent=transcription")!)
                request.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")
                let client = URLSession(configuration:.ephemeral)
                session = client
                let ws = client.webSocketTask(with:request)
                socket = ws
                ws.resume()
                timeout = Task {
                    try? await Task.sleep(for:.seconds(15))
                    if !Task.isCancelled {fail(id,"OpenAI voice connection timed out.")}
                }
                try await send(Self.configuration,to:ws)
                while capture.accepts(id) {
                    guard let message = try await RealtimeReceiveOwnership.receive(read:{try await ws.receive()},
                        stillCurrent:{self.capture.accepts(id)}) else {return}
                    let data:Data
                    switch message {
                    case .string(let line): data = Data(line.utf8)
                    case .data(let raw): data = raw
                    @unknown default: continue
                    }
                    guard let event = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {continue}
                    switch event["type"] as? String {
                    case "error","conversation.item.input_audio_transcription.failed":
                        throw GlideSpeechError("OpenAI transcription failed. Check model access and billing.")
                    case "session.updated" where !ready:
                        try await beginAudio(id,ws,fixture)
                        guard capture.accepts(id) else {return}
                        timeout?.cancel()
                        ready = true
                        connected?()
                    default:
                        if ready, let value = turns.consume(event) {output?(value)}
                    }
                }
            } catch {
                fail(id,(error as? GlideSpeechError)?.errorDescription ?? "OpenAI voice disconnected. Check your key and network.")
            }
        }
    }

    private func send(_ event:[String:Any],to ws:URLSessionWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject:event)
        try await ws.send(.string(String(decoding:data,as:UTF8.self)))
    }

    private func beginAudio(_ id:UUID,_ ws:URLSessionWebSocketTask,_ fixture:Data?) async throws {
        let (stream,sink) = AsyncThrowingStream<Data,Error>.makeStream(bufferingPolicy:.bufferingOldest(32))
        if let fixture {
            sink.yield(fixture)
            sink.finish()
        } else {
            try await device.start(id:id,onPCM:{ [clock] pcm in
                clock.add(pcm.count)
                if case .dropped = sink.yield(pcm) {sink.finish(throwing:GlideSpeechError("Audio backlog"))}
            }) {sink.finish(throwing:GlideSpeechError("Input changed"))}
        }
        guard capture.accepts(id) else {return}
        sender = Task {
            do {
                for try await pcm in stream {
                    guard capture.accepts(id) else {return}
                    try await send(["type":"input_audio_buffer.append","audio":pcm.base64EncodedString()],to:ws)
                }
            } catch {fail(id,"OpenAI voice input interrupted. Start Voice again.")}
        }
    }
}
