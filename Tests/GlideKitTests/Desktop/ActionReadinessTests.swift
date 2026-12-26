import XCTest
@testable import GlideMac

final class ActionReadinessTests: XCTestCase {
    @MainActor private func check(_ json: String) throws {
        try MacAgentHost.validateBatch(JSONDecoder().decode([MacAgentHost.UIAction].self, from: Data(json.utf8)))
    }

    @MainActor func testPreflightCoversLaterSteps() async throws {
        for bad in [#"{"type":"menu","path":["View"]}"#, #"{"type":"menu","path":["Tools"," "]}"#,
                    #"{"type":"key","key":"command","modifiers":["command"]}"#,
                    #"{"type":"scroll","dy":1e30}"#, #"{"type":"click_label","label":" "}"#,
                    #"{"type":"move","x":2}"#, #"{"type":"type","text":""}"#] {
            XCTAssertThrowsError(try check(#"[{"type":"type","text":"alpha"},"# + bad + "]")) {
                XCTAssertTrue($0.localizedDescription.contains("Action 2:"))
                XCTAssertTrue($0.localizedDescription.contains("No actions"))
            }
        }
        try check(#"[{"type":"hold","key":"shift"},{"type":"release"},{"type":"key","key":"a","modifiers":["command"]},{"type":"menu","path":["Format","Font","Bold"]},{"type":"scroll","dy":400}]"#)
    }

    @MainActor func testReferenceCannotBeUsedAsATargetOverride() async throws {
        let click = #"{"type":"click_label","label":"[glide-ref:live] Open"}"#
        try check("[" + click + "]")
        XCTAssertThrowsError(try check("[" + click + "," + click + "]"))
        XCTAssertThrowsError(try check(#"[{"type":"click","label":"[glide-ref:live] Open","x":1,"y":2}]"#))
        XCTAssertThrowsError(try check(#"[{"type":"click_label","label":"[glide-ref:live] Open","clicks":2}]"#))
        XCTAssertThrowsError(try check(#"[{"type":"click_label","label":"[glide-ref:live] Open","modifiers":["command"]}]"#))
    }

    func testDocumentReadbackCannotTreatPartialDataAsFresh() {
        typealias Read = MacAgentHost.Readback
        XCTAssertEqual(Read.document(previous: "one", sample: "one", invalidated: false), .unchanged)
        XCTAssertEqual(Read.document(previous: "one", sample: "two", invalidated: false), .changed)
        XCTAssertEqual(Read.document(previous: "one", sample: "one", invalidated: true), .changed)
        for dirty in [true, false] {
            XCTAssertEqual(Read.document(previous: "one", sample: "[Warning: timeout]", invalidated: dirty), .unavailable)
        }
    }
}

extension ActionReadinessTests {
    func testReadbackWaitNeedsStableActivity() {
        var gate = ObservationSettle(revision: 4)
        XCTAssertFalse(gate.ready(revision: 4, elapsed: .milliseconds(100)))
        XCTAssertFalse(gate.ready(revision: 6, elapsed: .milliseconds(110)))
        XCTAssertFalse(gate.ready(revision: 7, elapsed: .milliseconds(170)))
        XCTAssertFalse(gate.ready(revision: 7, elapsed: .milliseconds(200)))
        var stable = ObservationSettle(revision: 0)
        XCTAssertFalse(stable.ready(revision: 1, elapsed: .milliseconds(20)))
        XCTAssertFalse(stable.ready(revision: 1, elapsed: .milliseconds(80)))
        XCTAssertTrue(stable.ready(revision: 1, elapsed: .milliseconds(100)))
    }

    @MainActor func testNameEditorBoundaries() async throws {
        let actions = try JSONDecoder().decode([MacAgentHost.UIAction].self, from: Data(#"[{"type":"type","text":"draft"},{"type":"key","key":"a","modifiers":["command"]},{"type":"key","key":"return"},{"type":"key","key":"escape"},{"type":"key","key":"tab"},{"type":"click","x":42,"y":9}]"#.utf8))
        XCTAssertEqual(actions.map { $0.validInNameEditor }, [true,true,true,true,false,false])
        XCTAssertEqual(actions.map { $0.endsNameEditing }, [false,false,true,true,false,false])
    }

    func testVerifiedMethodsAreScopedAndRevocable() {
        var methods = VerifiedMethods()
        methods.record(bundle: "org.a", kind: "txt", method: .menu, verified: false)
        XCTAssertNil(methods.hint(bundle: "org.a", kind: "txt"))
        methods.record(bundle: "org.a", kind: "TXT", method: .shortcut, verified: true)
        XCTAssertTrue(methods.hint(bundle: "org.a", kind: "txt")?.contains("Command+S") == true)
        XCTAssertNil(methods.hint(bundle: "org.b", kind: "txt"))
        XCTAssertNil(methods.hint(bundle: "org.a", kind: "png"))
        methods.record(bundle: "org.a", kind: "txt", method: .shortcut, verified: false)
        XCTAssertNil(methods.hint(bundle: "org.a", kind: "txt"))
    }

    func testPersonalDestinationsRequireResolvableApplications() {
        let choices: [DesktopFacts.Service:String] = [.web:"unknown",.messaging:"ok",.email:"bad"]
        let value = DesktopFacts.preferredApps(choices) { id in
            guard id != "unknown" else { return nil }
            return URL(fileURLWithPath: id == "ok" ? "/Applications/Chat.app" : "/tmp/Other\napp.app")
        }
        XCTAssertTrue(value.contains("personal messages"))
        XCTAssertTrue(value.contains("Chat"))
        XCTAssertFalse(value.contains("/Applications"))
        XCTAssertFalse(value.contains("email"))
        XCTAssertFalse(value.contains("web"))
        XCTAssertEqual(DesktopFacts.preferredApps([:]) { _ in XCTFail(); return nil }, "")
    }
}
