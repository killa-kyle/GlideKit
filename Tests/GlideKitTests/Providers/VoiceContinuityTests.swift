@testable import GlideVoice
import XCTest
@preconcurrency import AVFoundation
@preconcurrency import Speech
@testable import GlideCore

private final class TestMicrophone: VoiceDevice, @unchecked Sendable {
    var starts = 0, stops = 0
    var send: VoiceBufferRelay.Consumer?
    var change: (@Sendable () -> Void)?
    @MainActor func start(id:UUID, onBuffer: VoiceBufferRelay.Consumer?, onPCM: (@Sendable (Data)->Void)?,
                          onConfigurationChange: @escaping @Sendable ()->Void) async throws {
        starts += 1
        send = onBuffer
        change = onConfigurationChange
    }
    func stop(id:UUID) { stops += 1 }
}

@MainActor private final class TestSpeech: VoiceRecognition {
    typealias Callback = @Sendable (String?,Bool,VoiceRecognitionFailure?) -> Void
    var callbacks: [Callback] = []
    var grants = 0
    var script: (Int,Callback) -> Void = { _,_ in }
    func authorize() async throws { grants += 1 }
    func start(_ request:SFSpeechAudioBufferRecognitionRequest, result:@escaping Callback) throws {
        XCTAssertTrue(request.requiresOnDeviceRecognition)
        callbacks.append(result)
        script(callbacks.count,result)
    }
    func cancel() {}
}

private final class Markers: @unchecked Sendable {
    var values:[Float] = []
    func receive(_ buffer:AVAudioPCMBuffer) { values.append(buffer.floatChannelData![0][0]) }
}

final class VoiceContinuityTests:XCTestCase {
    private func buffer(_ frames:Int = 1024, rate:Double = 24000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate:rate,channels:1)!
        let b = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(frames))!
        b.frameLength = b.frameCapacity
        return b
    }

    func testGapIsBoundedCopiedOrderedAndNeverRedelivered() {
        let relay = VoiceBufferRelay(), log = Markers()
        let b = buffer(12000)
        for i in 1...6 {
            b.floatChannelData![0][0] = Float(i)
            relay.push(b)
        }
        relay.attach { log.receive($0) }
        relay.detach(buffering:true)
        relay.attach { log.receive($0) }
        XCTAssertEqual(log.values,[3,4,5,6])
        relay.detach(buffering:true)
        relay.push(b)
        relay.detach(buffering:false)
        relay.push(b)
        relay.attach { log.receive($0) }
        relay.stop()
        relay.push(b)
        relay.attach { log.receive($0) }
        XCTAssertEqual(log.values,[3,4,5,6])
    }

    func testNoiseCannotTriggerSpeechButQuietHarmonicsStillCan() {
        for rate in [24000.0,48000.0] {
            for ms in [0,20,120,1000] {
                let detector = SpeechOnset(), b = buffer(rate:rate)
                var seed:UInt32 = 41
                for start in stride(from:0,to:Int(rate)*4,by:1024) {
                    for i in 0..<1024 {
                        seed = seed &* 1664525 &+ 1013904223
                        b.floatChannelData![0][i] = start+i < Int(rate)*ms/1000 ? (Float(seed)/Float(UInt32.max)-0.5)*0.1 : 0
                    }
                    XCTAssertFalse(detector.detect(b))
                }
            }
            let b = buffer(Int(rate)/4,rate:rate)
            for i in 0..<Int(b.frameLength) {
                let phase = 2 * Double.pi * Double(i) * 160 / rate
                b.floatChannelData![0][i] = Float(0.008 * (sin(phase)+sin(3*phase)+sin(7*phase)))
            }
            let detector = SpeechOnset()
            XCTAssertTrue(detector.detect(b))
            XCTAssertFalse(detector.detect(b))
        }
    }

    @MainActor func testIdleFailureStaleCallbackAndTwoCommandsUseOneTap() async throws {
        let mic = TestMicrophone(), speech = TestSpeech()
        let input = GlideSpeechInput(device:mic,recognition:speech)
        let ticket = input.interruption.ticket()
        var interruptions = 0
        speech.script = { n,reply in
            switch n {
            case 1: reply(nil,false,.idle)
            case 2: reply(nil,false,.failed("transient"))
            case 3:
                speech.callbacks[1]("obsolete",true,nil)
                reply("first",false,nil)
                reply("first question",true,nil)
                reply("duplicate",true,nil)
            default: reply("second",true,nil)
            }
        }
        defer { speech.script = { _,_ in } }
        let idle = try await input.hear(continuous:true,keepCapture:true)
        XCTAssertEqual(idle,"")
        XCTAssertNoThrow(try ticket.check())
        let first = try await input.hear(continuous:true,keepCapture:true,onset:{ interruptions += 1 })
        XCTAssertEqual(first,"first question")
        XCTAssertThrowsError(try ticket.check())
        input.suspendRecognition()
        let second = try await input.hear(continuous:true,keepCapture:true,onset:{ interruptions += 1 })
        XCTAssertEqual(second,"second")
        XCTAssertEqual(interruptions,2)
        XCTAssertEqual(mic.starts,1)
        XCTAssertEqual(speech.grants,1)
        XCTAssertEqual(mic.stops,0)
        input.stop()
        input.stop()
        XCTAssertEqual(mic.stops,1)
    }

    @MainActor func testStopInvalidatesLateFinalAndReleasesDevice() async {
        let mic = TestMicrophone(), speech = TestSpeech()
        let input = GlideSpeechInput(device:mic,recognition:speech)
        do {
            _ = try await input.hear(continuous:true,keepCapture:true,onset:{ XCTFail() },ready:{
                input.stop()
                speech.callbacks[0]("late",true,nil)
            },update:{ _ in XCTFail() })
            XCTFail("Stop returned a command")
        } catch { XCTAssertTrue(error is CancellationError) }
        await Task.yield()
        XCTAssertEqual(mic.stops,1)
        XCTAssertNil(input.interruption.lastInterruption)
    }

    @MainActor func testPersistentFailureStopsAfterBoundedRetries() async {
        let mic = TestMicrophone(), speech = TestSpeech()
        let input = GlideSpeechInput(device:mic,recognition:speech)
        speech.script = { _,reply in reply(nil,false,.failed("unavailable")) }
        do {
            _ = try await input.hear(continuous:true,keepCapture:true)
            XCTFail("Failed recognizer returned a command")
        } catch { XCTAssertEqual(error.localizedDescription,"unavailable") }
        XCTAssertEqual(speech.callbacks.count,4)
        XCTAssertEqual(mic.starts,1)
        XCTAssertEqual(mic.stops,1)
    }
}

extension VoiceContinuityTests {
    func testUnconfirmedPrefixRetainedOnceThenClearedOnWords() {
        let relay = VoiceBufferRelay(), log = Markers()
        let b = buffer(2400)
        relay.attach { _ in }
        for i in 1...6 {
            b.floatChannelData![0][0] = Float(i)
            relay.push(b)
        }
        relay.detach(buffering:true,preservePrefix:true)
        relay.attach { log.receive($0) }
        XCTAssertEqual(log.values,[4,5,6])
        relay.push(b)
        relay.confirm()
        relay.detach(buffering:true,preservePrefix:true)
        relay.attach { log.receive($0) }
        XCTAssertEqual(log.values,[4,5,6,6])
    }

    @MainActor func testSpeechAfterOldNoiseDeadlineDoesNotRestartCapture() async throws {
        let mic = TestMicrophone(), speech = TestSpeech()
        let input = GlideSpeechInput(device:mic,recognition:speech)
        defer { input.stop() }
        let b = buffer(4096)
        for i in 0..<4096 { b.floatChannelData![0][i] = 0.1 }
        var starts = 0
        let answer = try await input.hear(continuous:true,keepCapture:true,onset:{ starts += 1 },ready:{
            mic.send?(b)
            Task { @MainActor in
                do { try await Task.sleep(for:.milliseconds(3150)) } catch { return }
                XCTAssertNil(input.interruption.lastInterruption)
                speech.callbacks[0]("delayed speech",true,nil)
            }
        })
        XCTAssertEqual(answer,"delayed speech")
        XCTAssertEqual(starts,1)
        XCTAssertEqual(mic.starts,1)
        XCTAssertEqual(speech.callbacks.count,1)
    }

    @MainActor func testWakeListenerNeverCancelsTheDesktopTask() async throws {
        let mic = TestMicrophone(), speech = TestSpeech()
        let input = GlideSpeechInput(device:mic,recognition:speech)
        defer { input.stop() }
        var wakes = 0
        speech.script = { n,reply in reply(n == 1 ? "speaker echo" : "hey glide",true,nil) }
        try await input.listenForInterruption(keepCapture:true) { wakes += 1 }
        XCTAssertEqual(wakes,1)
        XCTAssertNil(input.interruption.lastInterruption)
        XCTAssertEqual(mic.starts,1)
        XCTAssertEqual(mic.stops,0)
    }

    @MainActor func testEmptyFinalNeverCommitsPartial() async throws {
        let mic = TestMicrophone(), speech = TestSpeech()
        let input = GlideSpeechInput(device:mic,recognition:speech)
        speech.script = { _,reply in
            reply("partial",false,nil)
            reply("",true,nil)
        }
        let result = try await input.hear()
        XCTAssertEqual(result,"")
        XCTAssertEqual(mic.stops,1)
    }
}
