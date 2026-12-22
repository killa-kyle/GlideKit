import XCTest
import GlideHarness
import GlideToolLoop

private actor Surface: GlideObservationSource {
    let tools = [try! GlideToolDefinition(name: "act", description: "", parameters: [:])]
    let updateID: String?
    let initialImage: Bool
    let updateImage: Bool
    let delayed: Bool
    private(set) var actions = 0
    private(set) var checks = 0
    init(_ id: String?, delayed: Bool = false, initialImage: Bool = true, updateImage: Bool = true) {
        updateID = id
        self.delayed = delayed
        self.initialImage = initialImage
        self.updateImage = updateImage
    }
    func picture(_ label: String) -> GlideImageAttachment {
        try! .init(label: label, jpeg: Data([255,216,255,255,217]))
    }
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        actions += 1
        return .init(callID: call.id, output: "dispatched", images: initialImage ? [picture("before")] : [],
                     effect: .pending(target: "local", reason: "pending"))
    }
    func changedObservation(for ids: Set<String>, ticket: GlideInterruption.Ticket) async -> GlideToolResult? {
        checks += 1
        guard let updateID else { return nil }
        if delayed { try? await Task.sleep(for: .seconds(3)) }
        return .init(callID: updateID, output: "updated", images: updateImage ? [picture("after")] : [])
    }
}

private actor Reader: GlideAgentProvider {
    private(set) var inputs: [[GlideTranscriptItem]] = []
    func resetConnection() async {}
    func stop() async {}
    func runTurn(instructions: String, tools: [GlideToolDefinition], transcript: [GlideTranscriptItem],
                 incremental: [GlideTranscriptItem], onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
                 onTextDelta: @escaping @Sendable (String) async -> Void,
                 onFirstToken: @escaping @Sendable () async -> Void) async throws -> GlideProviderTurn {
        inputs.append(incremental)
        if inputs.count == 1 {
            let call = GlideToolCall(id: "current", name: "act", arguments: Data("{}".utf8))
            await onToolCall(call)
            return .init(text: "", toolCalls: [call])
        }
        return .init(text: inputs.count == 2 ? "first" : "revised", toolCalls: [])
    }
}

final class ContinuityTests: XCTestCase {
    func testOnlyCurrentChangeReplacesStaleAnswerAndNeverReissuesInput() async {
        for id in [nil, "other", "current"] {
            let surface = Surface(id)
            let provider = Reader()
            let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                                            options: .init(instructions: "", modelOwnedCompletion: true))
            await runtime.submit("run")
            let inputs = await provider.inputs
            let actions = await surface.actions
            let checks = await surface.checks
            XCTAssertEqual(actions, 1)
            XCTAssertEqual(checks, 1)
            XCTAssertEqual(inputs.count, id == "current" ? 3 : 2)
            let history = await runtime.transcript
            XCTAssertEqual(history.count, 4)
            guard case .assistant(let answer, _) = history.last else { return XCTFail() }
            XCTAssertEqual(answer, id == "current" ? "revised" : "first")
            if id == "current" {
                guard case .toolResult(let result) = inputs.last?.last else { return XCTFail() }
                XCTAssertEqual(result.images.map(\.label), ["after"])
                XCTAssertTrue(result.output.contains("dispatched"))
                XCTAssertTrue(result.output.contains("updated"))
                XCTAssertEqual(result.effects.count, 1)
            }
        }
    }

    func testStopDuringConfirmationDropsUpdate() async throws {
        let surface = Surface("current", delayed: true)
        let provider = Reader()
        let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                                        options: .init(instructions: "", modelOwnedCompletion: true))
        let run = Task { await runtime.submit("run") }
        for _ in 0..<100 where await surface.checks == 0 { try await Task.sleep(for: .milliseconds(10)) }
        await runtime.stop()
        await run.value
        let inputs = await provider.inputs
        let history = await runtime.transcript
        XCTAssertEqual(inputs.count, 2)
        guard case .toolResult(let result) = history.last else { return XCTFail() }
        XCTAssertEqual(result.images.map(\.label), ["before"])
    }
}

extension ContinuityTests {
    func testTextOnlyRefreshNeverWidensSharing() async {
        for offersImage in [false, true] {
            let surface = Surface("current", initialImage: false, updateImage: offersImage)
            let provider = Reader()
            let runtime = GlideAgentRuntime(provider: provider, executor: surface,
                options: .init(instructions: "", modelOwnedCompletion: true))
            await runtime.submit("read")
            let inputs = await provider.inputs
            XCTAssertEqual(inputs.count, offersImage ? 2 : 3)
            guard case .toolResult(let result) = inputs.last?.last else { return XCTFail() }
            XCTAssertTrue(result.images.isEmpty)
            XCTAssertEqual(result.output.contains("updated"), !offersImage)
        }
    }
}
