import XCTest
import GlideHarness
@testable import GlideMac
@testable import GlideToolLoop

final class ObservationPresentationTests: XCTestCase {
    private let body = (0..<60).map { "row \($0) repeated header" }.joined(separator: "\n")
    private func item(_ text: String, _ scope: String = "1", error: Bool = false) -> GlideTranscriptItem {
        .toolResult(.init(callID: UUID().uuidString, output: "Storage unverified\n\(text)\nButton at 45,70",
                          isError: error, excerpt: .init(scope: [scope], text: text)))
    }
    func testRetainsFullEvidenceAndCurrentControls() {
        let edit = body.replacingOccurrences(of: "row 24", with: "updated 24")
        let original = [item(body),item(edit),item(body)]
        let shown = GlideTranscriptItem.compactingObservations(original)
        guard case let .toolResult(changed) = shown[1], case let .toolResult(same) = shown[2],
              case let .toolResult(raw) = original[1] else { return XCTFail() }
        XCTAssertEqual(shown.first,original.first)
        XCTAssertTrue(raw.output.contains(edit))
        XCTAssertTrue(changed.output.hasPrefix("Storage unverified\n"))
        XCTAssertTrue(changed.output.contains("updated 24"))
        XCTAssertTrue(changed.output.hasSuffix("Button at 45,70"))
        XCTAssertTrue(same.output.contains("unchanged"))
        XCTAssertEqual(shown,GlideTranscriptItem.compactingObservations(original))
    }
    func testFocusedPageKeepsRowsControlsAndFullReadFallback() {
        let page = String(repeating: body + "\n", count: 6)
        let rows = "Capacity | 3 | litres\nCapacity | 5 | US gallons"
        let observation = GlideToolResult(callID: "page", output: rows + "\n" + page + "Next (3,4)",
            excerpt: .init(scope: ["document"], text: page, hasSeparateFieldReadback: true))
        let full = item(page, "document")
        let history: [GlideTranscriptItem] = [.toolResult(observation), full]
        let shown = GlideTranscriptItem.compactingObservations(history)
        guard case .toolResult(let result) = shown[0] else { return XCTFail() }
        XCTAssertTrue(result.output.hasPrefix(rows))
        XCTAssertTrue(result.output.contains("read_document"))
        XCTAssertTrue(result.output.hasSuffix("Next (3,4)"))
        XCTAssertLessThan(result.output.utf8.count, page.utf8.count / 2)
        XCTAssertEqual(shown[1], full)
        XCTAssertEqual(history[0], .toolResult(observation))
    }

    func testFailOpenOnChangeOfScopeOrUncertainEvidence() {
        for separator in [item(body,"2"), .user(text:"next",images:[]), item(body,error:true),
                          item(String(repeating:"z",count:800)),
                          .toolResult(.init(callID:"x",output:body+body,excerpt:.init(scope:["1"],text:body)))] {
            let items = [item(body),separator,item(body)]
            XCTAssertEqual(GlideTranscriptItem.compactingObservations(items),items)
        }
    }
    @MainActor func testNewEntryShortcutsProtectSingleReplacement() throws {
        func requiresCheck(_ key: String, _ modifiers: [String] = []) throws -> Bool {
            let data = try JSONSerialization.data(withJSONObject: ["type":"key","key":key,"modifiers":modifiers] as [String:Any])
            return try JSONDecoder().decode(MacAgentHost.UIAction.self,from:data).needsFreshEditor
        }
        XCTAssertTrue(try requiresCheck("return"))
        XCTAssertTrue(try requiresCheck("command+n"))
        XCTAssertTrue(try requiresCheck("n",["command"]))
        XCTAssertFalse(try requiresCheck("command+a"))
        XCTAssertFalse(try requiresCheck("command+l"))
    }
    func testPartialViewsCanOnlyReuseIdenticalText() {
        let partial = GlideTranscriptItem.toolResult(.init(callID:"p",output:body,
            excerpt:.init(scope:["1"],text:body,partial:true)))
        let items = [partial,item(body + "\nnew")]
        XCTAssertEqual(GlideTranscriptItem.compactingObservations(items),items)
        let repeated = [partial,item(body)]
        XCTAssertNotEqual(GlideTranscriptItem.compactingObservations(repeated),repeated)
    }
    func testBoundedDescriptionsRetainLateMatchAndEdges() {
        let controls = NavigationRecovery(goal: "show invoices")
        let labels = ["first"] + (0..<80).map { "other \($0) " + String(repeating:"x", count:100) }
            + ["invoices","last"]
        let kept = controls.foldedDescriptions(labels)
        XCTAssertEqual(kept.first,"first")
        XCTAssertEqual(Array(kept.dropLast().suffix(2)),["invoices","last"])
        XCTAssertTrue(kept.last!.contains("omitted"))
        XCTAssertLessThan(kept.joined().utf8.count,3300)
        XCTAssertEqual(controls.foldedDescriptions(["one","two"]),["one","two"])
    }
    func testRemovalAndUnicodeAreExplicit() {
        let old = "caf\u{e9}\nduplicate\nduplicate\n" + body
        let new = "cafe\u{301}\nduplicate\n" + body
        let items = [item(old),item(new)]
        guard case let .toolResult(r) = GlideTranscriptItem.compactingObservations(items)[1] else {return XCTFail()}
        XCTAssertTrue(r.output.contains("Replace 2 intervening lines with 1"))
    }
}

private actor ReadTwice: GlideToolChoiceProvider {
    private var step = 0
    func runTurn(
        toolChoice: GlideToolChoice, instructions: String, tools: [GlideToolDefinition],
        transcript: [GlideTranscriptItem], incremental: [GlideTranscriptItem],
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn {
        step += 1
        XCTAssertEqual(Array(transcript.suffix(incremental.count)),incremental)
        if step <= 2 {
            let call = GlideToolCall(id: "read-\(step)", name: "read", arguments: Data("{}".utf8))
            await onToolCall(call)
            return .init(text:"",toolCalls:[call])
        }
        guard case .toolResult(let receipt) = incremental.last else {throw GlideAgentError.transport("Missing result")}
        return .init(text:receipt.output,toolCalls:[])
    }
    func resetConnection() async {}
    func stop() async {}
}

private actor RepeatedWindow: GlideToolExecutor {
    nonisolated let tools = [try! GlideToolDefinition(name:"read",description:"Read",parameters:[:],isReadOnly:true)]
    func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
        let body = String(repeating:"Window contents\n",count:70)
        return .init(callID:call.id,output:body,excerpt:.init(scope:["window"],text:body))
    }
}

extension ObservationPresentationTests {
    func testProviderViewMatchesReplayAndRawTranscriptSurvives() async {
        for compact in [true,false] {
            let runtime = GlideAgentRuntime(provider: ReadTwice(),executor: RepeatedWindow(),
                options:.init(instructions:"Read twice", modelOwnedCompletion:true, incrementalObservations:compact))
            await runtime.submit("Read")
            let history = await runtime.transcript
            guard case .assistant(let reply,_) = history.last,
                  case .toolResult(let original) = history.dropLast().last else {return XCTFail()}
            XCTAssertTrue(original.output.contains("Window contents"))
            XCTAssertEqual(reply.contains("unchanged"),compact)
        }
    }
}
