import AppKit
import XCTest
import GlideKit
@testable import GlideMac

final class RepeatedLinkTests: XCTestCase {
    func testMatchRequiresEveryDestinationIncludingQueryAndFragment() {
        typealias Choice = MacAgentHost.LabelChoice
        let a = "https://example.org/details?id=3"
        XCTAssertEqual(Choice.sharedDestination([a,a]), a)
        for conflict: String? in [nil, a + "#other", a + "4", "https://example.org/"] {
            XCTAssertNil(Choice.sharedDestination([a, conflict]))
        }
        for unsafe in ["file:///tmp/x", "https://me@example.org/x", "mailto:test@example.org", "javascript:void(0)"] {
            XCTAssertNil(Choice.sharedDestination([unsafe,unsafe]))
        }
    }

    @MainActor func testRepeatedLinkOffersBoundReferenceWithoutClicking() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let label = env["GLIDE_LINK_FIXTURE"], let title = env["GLIDE_TABLE_FIXTURE"],
              let id = env["GLIDE_NAV_APP"] else { throw XCTSkip("Requires the disposable browser fixture.") }
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: id).first)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let windows = try XCTUnwrap(GlideAccessibility.attribute(root, kAXWindowsAttribute) as? [AXUIElement])
        let window = try XCTUnwrap(windows.first { GlideAccessibility.attribute($0, kAXTitleAttribute) as? String == title })
        let target = MacAgentHost.ResolvedWindow(app: app, root: root, window: window,
            windowID: try XCTUnwrap(GlideAccessibility.windowID(for: window)), title: title,
            bounds: try XCTUnwrap(GlideAccessibility.bounds(of: window)))
        if !target.hasKeyboardFocus {
            app.activate()
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            for _ in 0..<20 where !target.hasKeyboardFocus { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertTrue(target.hasKeyboardFocus)
        let host = MacAgentHost(includeImages: { false }, settingsValid: { true })
        let signal = GlideInterruption()
        var row: AXUIElement?
        XCTAssertThrowsError(try host.locateControlByLabel(label, in: target, row: &row, ticket: signal.ticket())) {
            XCTAssertFalse($0.localizedDescription.contains("private-query"))
            XCTAssertTrue($0.localizedDescription.contains("glide-ref"), $0.localizedDescription)
        }
        let choice = try XCTUnwrap(host.labelChoices.values.first)
        XCTAssertTrue(choice.linkDestination?.contains("private-query") == true)
        try choice.validate(target, host: host)
        var stale = choice
        stale.linkDestination = "https://example.org/stale"
        XCTAssertThrowsError(try stale.validate(target, host: host))
        signal.interrupt()
        XCTAssertThrowsError(try choice.validate(target, host: host))
    }
}
