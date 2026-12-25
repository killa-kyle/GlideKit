#if DEBUG
import AppKit
import XCTest
@testable import GlideMac
import GlideCore

final class ConcurrentInputTests: XCTestCase {
    private enum Mode { case normal, refocus, cancel }

    @MainActor func testConcurrentInput() async throws {
        guard let helper = ProcessInfo.processInfo.environment["GLIDE_INPUT_FIXTURE"] else {
            throw XCTSkip("Set GLIDE_INPUT_FIXTURE to the live suite helper for the isolated AppKit test.")
        }
        for mode in [Mode.normal, .refocus, .cancel] {
            try await replay(mode, helper: helper)
        }
    }

    @MainActor private func launch(_ helper: String) async throws -> (Process, DesktopWindow) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = ["input-fixture"]
        try process.run()
        var fixture: DesktopWindow?
        defer { if fixture == nil && process.isRunning { process.terminate() } }
        for _ in 0..<80 {
            if let app = NSRunningApplication(processIdentifier: process.processIdentifier), app.isActive,
               let candidate = try? DesktopWindow(app),
               DesktopWindow.name(candidate.window) == "Glide isolated input fixture" {
                fixture = candidate
                break
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        return (process, try XCTUnwrap(fixture))
    }

    @MainActor func testSelectedNameSurvivesNewEntryShortcut() async throws {
        let key = "GLIDE_INPUT_FIXTURE"
        guard let helper = ProcessInfo.processInfo.environment[key] else { throw XCTSkip("Requires \(key)") }
        let (process,fixture) = try await launch(helper)
        defer { if process.isRunning { process.terminate() } }
        let host = MacAgentHost(includeImages:{false},settingsValid:{true})
        let target = MacAgentHost.ResolvedWindow(app:fixture.owner,root:fixture.root,window:fixture.window,
            windowID:try XCTUnwrap(GlideAccessibility.windowID(for:fixture.window)),title:try fixture.title(),
            bounds:try XCTUnwrap(fixture.bounds(of:fixture.window)))
        let raw = try XCTUnwrap(fixture.attr(fixture.root,kAXFocusedUIElementAttribute))
        let field = raw as! AXUIElement
        let original = "Existing name"
        XCTAssertEqual(AXUIElementSetAttributeValue(field,kAXValueAttribute as CFString,original as CFString),.success)
        var range = CFRange(location:0,length:original.utf16.count)
        let selection = try XCTUnwrap(AXValueCreate(.cfRange,&range))
        XCTAssertEqual(AXUIElementSetAttributeValue(field,kAXSelectedTextRangeAttribute as CFString,selection),.success)
        XCTAssertEqual(host.editorSelection(field)?.length,original.utf16.count)
        let previous = try JSONDecoder().decode(MacAgentHost.UIAction.self,from:Data(#"{"type":"key","key":"return"}"#.utf8))
        let action = try JSONDecoder().decode(MacAgentHost.UIAction.self,from:Data(#"{"type":"type","text":"New item"}"#.utf8))
        var mouse: CGEvent?
        var modifiers = [CGEvent]()
        do {
            try await host.executeOneAction(action,target:target,transform:nil,selectingCopy:false,
                ticket:GlideInterruption().ticket(),heldMouse:&mouse,heldModifiers:&modifiers,
                batchTyping:previous.needsFreshEditor)
            XCTFail("Unexpected replacement")
        } catch let barrier as MacAgentHost.InputBarrier {
            XCTAssertTrue(barrier.beforeDispatch)
            XCTAssertTrue(barrier.feedback.contains("selected text"))
        }
        XCTAssertEqual(fixture.attr(field,kAXValueAttribute) as? String,original)
    }

    @MainActor func testBackgroundPressKeepsForegroundEditor() async throws {
        let key = "GLIDE_INPUT_FIXTURE"
        guard let helper = ProcessInfo.processInfo.environment[key] else { throw XCTSkip("Requires \(key)") }
        let (agent, background) = try await launch(helper)
        defer { if agent.isRunning { agent.terminate() } }
        let (user, foreground) = try await launch(helper)
        defer { if user.isRunning { user.terminate() } }
        func press(_ window: DesktopWindow) throws {
            let button = try XCTUnwrap(window.find(["AXButton"]).first {
                window.attr($0,kAXTitleAttribute) as? String == "Change focus"
            })
            try window.activate(button)
        }
        func contents(_ window: DesktopWindow) throws -> [String] {
            try window.find(["AXTextField"]).compactMap {window.attr($0,kAXValueAttribute) as? String}.sorted()
        }
        try press(foreground)
        try await Task.sleep(for:.milliseconds(100))
        XCTAssertEqual(try contents(foreground),["","user"])
        XCTAssertEqual(try contents(background),["",""])
        let focus = try XCTUnwrap(foreground.attr(foreground.root,kAXFocusedUIElementAttribute))
        XCTAssertTrue(foreground.owner.isActive)
        try press(background)
        try await Task.sleep(for:.milliseconds(150))
        XCTAssertEqual(try contents(background),["","user"])
        XCTAssertEqual(try contents(foreground),["","user"])
        XCTAssertTrue(foreground.owner.isActive)
        XCTAssertTrue(CFEqual(focus,foreground.attr(foreground.root,kAXFocusedUIElementAttribute)))
    }

    @MainActor private func replay(_ mode: Mode, helper: String) async throws {
        let (process,window) = try await launch(helper)
        defer {
            VirtualInput.afterLiteral = nil
            if process.isRunning { process.terminate() }
        }
        let fields = try window.find(["AXTextField"])
        let button = try XCTUnwrap(window.find(["AXButton"]).first {
            window.attr($0,kAXTitleAttribute) as? String == "Change focus"
        })
        func values() -> [String] {
            fields.compactMap {window.attr($0,kAXValueAttribute) as? String}.sorted()
        }
        XCTAssertEqual(values(), ["",""])
        let prefix = "abcdefghijklmnop"
        let batch = try XCTUnwrap(InputBatch.parse("type “\(prefix)qrst”; type “TAIL”",explicitActions:true))
        let input = try VirtualInput(batch,target:window)
        var confirmed = [String]()
        VirtualInput.afterLiteral = { _, chunk in
            confirmed.append(chunk)
            switch mode {
            case .normal: break
            case .refocus: XCTAssertEqual(AXUIElementPerformAction(button,kAXPressAction as CFString),.success)
            case .cancel: withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let task = Task { @MainActor in try await input.run {_,_ in} }
        do {
            try await task.value
            XCTAssertEqual(mode,.normal)
        } catch is CancellationError {
            XCTAssertEqual(mode,.cancel)
        } catch is GlideEditorSnapshot.DeliveryChanged {
            XCTAssertEqual(mode,.refocus)
        }
        try await Task.sleep(for:.milliseconds(100))
        XCTAssertEqual(confirmed,[prefix])
        XCTAssertFalse(input.holding)
        XCTAssertEqual(values(), [mode == .refocus ? "user" : "", mode == .normal ? prefix+"qrstTAIL" : prefix].sorted())
    }
}
#endif
