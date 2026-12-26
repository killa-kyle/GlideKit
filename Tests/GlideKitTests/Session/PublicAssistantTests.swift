import XCTest
import AVFoundation
import GlideKit

// No @testable import. No microphone, credentials, network or synthetic input.
private actor RejectNetwork: GlideAgentProvider {
    func runTurn(instructions: String, tools: [GlideToolDefinition], transcript: [GlideTranscriptItem],
                 incremental: [GlideTranscriptItem],
                 onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
                 onTextDelta: @escaping @Sendable (String) async -> Void,
                 onFirstToken: @escaping @Sendable () async -> Void) async throws -> GlideProviderTurn {
        XCTFail("An unapproved turn reached the provider")
        throw CancellationError()
    }
    func resetConnection() async {}
    func stop() async {}
}

@MainActor private final class TestOutput: GlideSpeechOutput {
    var completions: [@MainActor (Bool) -> Void] = []
    var stops = 0
    func speak(_ utterance: AVSpeechUtterance, completion: @escaping @MainActor (Bool) -> Void) {
        completions.append(completion)
    }
    func stop() { stops += 1 }
}

final class PublicAssistantTests: XCTestCase {
    @MainActor func testDesktopPolicyThroughPublicSession() {
        let standard = GlideDecisionPolicy.desktopInstructions(assistantName: "Orchard")
        XCTAssertTrue(standard.hasPrefix("You are Orchard,"))
        XCTAssertTrue(standard.contains("Use calculate"))
        XCTAssertEqual(standard.components(separatedBy: GlideDecisionPolicy.guidance).count, 2)
        let reduced = GlideDecisionPolicy.desktopInstructions(assistantName: "Orchard", includeCalculator: false)
        XCTAssertFalse(reduced.contains("Use calculate"))
        XCTAssertTrue(reduced.contains("Base decisions on current observations"))
        let voice = GlideVoiceSession(output: TestOutput())
        let assistant = GlideAssistantSession(provider: RejectNetwork(), assistantName: "Orchard",
            voice: voice, settingsValid: { true }, onRequestApproval: { _,_ in XCTFail("Unexpected approval") })
        XCTAssertTrue(assistant.voice === voice)
        XCTAssertFalse(assistant.isRunning)
        assistant.stop()
    }

    @MainActor func testPlaybackOnlyResumesForCurrentUtterance() async throws {
        let output = TestOutput()
        let voice = GlideVoiceSession(output: output)
        voice.start(files: [])
        defer { voice.stop() }
        voice.say("First")
        voice.say("Second")
        XCTAssertEqual(output.completions.count, 2)
        output.completions[0](true)
        XCTAssertEqual(voice.speakingText, "Second")
        XCTAssertEqual(voice.replies, 0)
        output.completions[1](true)
        XCTAssertEqual(voice.replies, 1)
        XCTAssertFalse(voice.speaking)
        voice.stop()
        output.completions[1](true)
        XCTAssertEqual(voice.phase, "")
        XCTAssertFalse(voice.enabled)
    }

    @MainActor func testReplyPreferenceIsReadOnEachCall() async {
        let output = TestOutput()
        var enabled = false
        let voice = GlideVoiceSession(output: output, readReplies: { enabled })
        voice.start(files: [])
        defer { voice.stop() }
        voice.say("Disabled")
        XCTAssertTrue(output.completions.isEmpty)
        enabled = true
        voice.say("Enabled")
        XCTAssertTrue(voice.speaking)
        voice.interrupt()
        XCTAssertFalse(voice.speaking)
        XCTAssertTrue(voice.enabled)
    }

    func testCustomWakePhraseAndStaleRealtimeTranscripts() {
        var turns = RealtimeTurns(wakePhrase: "Hey Example")
        turns.playback(true, at: 10)
        for (i, words) in ["Hey Glide", "Hey, Example!"].enumerated() {
            let id = String(i)
            XCTAssertNil(turns.consume(["type":"input_audio_buffer.speech_started",
                "item_id":id, "audio_start_ms":100+i]))
            let final: [String:Any] = ["type":"conversation.item.input_audio_transcription.completed",
                "item_id":id, "transcript":words]
            XCTAssertEqual(turns.consume(final), i == 1 ? .interrupt : nil)
            XCTAssertNil(turns.consume(final))
        }
    }

    @MainActor func testSpeechInterruptsReviewAndStaleApprovalCannotResume() async throws {
        var requests: [UUID] = []
        let voice = GlideVoiceSession(output: TestOutput())
        let assistant = GlideAssistantSession(provider: RejectNetwork(), instructions: "Test", voice: voice,
            settingsValid: { true }, onRequestApproval: { id, _ in requests.append(id) })
        defer { assistant.stop() }
        assistant.connectVoice { "Review" }
        voice.receive?("First")
        for _ in 0..<100 where requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let first = try XCTUnwrap(requests.first)
        voice.speechStarted?()
        XCTAssertFalse(assistant.isRunning)
        voice.receive?("Correction")
        for _ in 0..<100 where requests.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let second = try XCTUnwrap(requests.last)
        XCTAssertNotEqual(first, second)
        assistant.resolveApproval(first, approved: true)
        XCTAssertTrue(assistant.isRunning)
        assistant.resolveApproval(second, approved: false)
        for _ in 0..<100 where assistant.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(assistant.isRunning)
    }

    @MainActor func testPolicyRevocationBlocksPendingSharing() async throws {
        var request: UUID?
        var valid = true
        let assistant = GlideAssistantSession(provider: RejectNetwork(), instructions: "Test",
            voice: GlideVoiceSession(output: TestOutput()), settingsValid: { valid },
            onRequestApproval: { id, _ in request = id })
        defer { assistant.stop() }
        assistant.submit("Call Ari", sharingReview: "Review",
                         recipient: .init(mention: "Ari", candidates: ["Ari Lee"]))
        for _ in 0..<100 where request == nil { try await Task.sleep(for: .milliseconds(5)) }
        valid = false
        assistant.resolveApproval(try XCTUnwrap(request), approved: true)
        for _ in 0..<100 where assistant.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(assistant.isRunning)
    }

    @MainActor func testDriverAndUIAvailableThroughUmbrella() {
        let voice = GlideVoiceSession(output: TestOutput())
        let driver: any GlideDriver = GlideMacDriver(voice: voice)
        _ = GlideServer(driver: driver)
        _ = GlideVoiceControls(voice: voice, stoppable: false, toggle: {}, stop: {})
        _ = GlideVoiceCaption(voice: voice)
        _ = GlideActionReview(proposal: "Check this")
        let host = MacAgentHost(includeImages: { false })
        XCTAssertFalse(host.canContinue)
        XCTAssertFalse(host.tools.isEmpty)
    }
}

private actor SuspendedProvider: GlideAgentProvider {
    private(set) var calls = 0
    private(set) var drained = false
    func resetConnection() async {}
    func stop() async {}
    func runTurn(instructions: String, tools: [GlideToolDefinition], transcript: [GlideTranscriptItem],
                 incremental: [GlideTranscriptItem],
                 onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
                 onTextDelta: @escaping @Sendable (String) async -> Void,
                 onFirstToken: @escaping @Sendable () async -> Void) async throws -> GlideProviderTurn {
        calls += 1
        defer { drained = true }
        try await Task.sleep(for: .seconds(2))
        return GlideProviderTurn(text: "Old response", toolCalls: [])
    }
}

private struct NoDesktop: GlideToolExecutor {
    let tools: [GlideToolDefinition] = []
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        XCTFail("Unexpected input")
        return .init(callID: call.id, output: "No input")
    }
}

extension PublicAssistantTests {
    func testSupersededTurnDrainsBeforeReviewAndDenialDoesNotReachModel() async throws {
        let provider = SuspendedProvider()
        let runtime = GlideAgentRuntime(provider: provider, executor: NoDesktop(), options: .init(instructions: "Test"))
        let first = Task { await runtime.submit("Previous") }
        for _ in 0..<100 {
            if await provider.calls == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await runtime.submitAuthorized("Correction", contextProvider: {
            let drained = await provider.drained
            XCTAssertTrue(drained)
            return nil
        }, onEvent: { _ in XCTFail("Unapproved turn emitted an event") })
        await first.value
        let count = await provider.calls
        let transcript = await runtime.transcript
        XCTAssertEqual(count, 1)
        XCTAssertEqual(transcript, [.user(text: "Previous", images: [])])
    }

    @MainActor func testVoiceConfirmationIsNotACommandOrAnApproval() async {
        let assistant = GlideAssistantSession(provider: RejectNetwork(), instructions: "Test",
            voice: GlideVoiceSession(output: TestOutput()), settingsValid: { true },
            onRequestApproval: { _,_ in XCTFail("Spoken confirmation initiated a request") })
        assistant.connectVoice { "Review" }
        assistant.voice.receive?("Go ahead!")
        XCTAssertFalse(assistant.isRunning)
        XCTAssertEqual(GlideSpokenCommand("Stop listening."), .stopListening)
        XCTAssertEqual(GlideSpokenCommand("New conversation"), .newConversation)
        XCTAssertEqual(GlideSpokenCommand("Change the heading"), .request)
    }
}

extension PublicAssistantTests {
    @MainActor func testOptionalArithmetic() async throws {
        let host = MacAgentHost(options: .init(includeCalculator: true), includeImages: { false }, settingsValid: { true })
        let standard = MacAgentHost(includeImages: { false }, settingsValid: { true })
        XCTAssertFalse(standard.tools.contains { $0.name == "calculate" })
        XCTAssertTrue(host.tools.contains { $0.name == "calculate" && $0.isReadOnly })
        let gate = GlideInterruption()
        func call(_ op: String, _ a: String, _ b: String) throws -> GlideToolCall {
            GlideToolCall(id: "n", name: "calculate", arguments: try JSONEncoder().encode(["operation":op,"left":a,"right":b]))
        }
        for (op, a, b, value) in [("multiply","28.5","0.0254","0.7239"), ("add","0.1","0.2","0.3"),
                                  ("subtract","-3","1","-4"), ("divide","17","4","4.25")] {
            let result = await host.execute(try call(op,a,b), ticket: gate.ticket())
            XCTAssertFalse(result.isError)
            XCTAssertEqual(result.output, value)
        }
        for (a, b) in [("1","0"),("3ft","2"),("1,200","3"),("2+3","4"),("1e100","1")] {
            let result = await host.execute(try call("divide",a,b), ticket: gate.ticket())
            XCTAssertTrue(result.isError)
        }
        let valid = try call("add","1","2")
        let disabled = await standard.execute(valid, ticket: gate.ticket())
        XCTAssertTrue(disabled.isError)
        let stale = gate.ticket()
        gate.interrupt()
        let cancelled = await host.execute(valid, ticket: stale)
        XCTAssertTrue(cancelled.interrupted)
    }
}
