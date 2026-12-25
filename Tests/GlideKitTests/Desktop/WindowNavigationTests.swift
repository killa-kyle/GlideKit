import AppKit
import XCTest
import GlideKit

final class WindowNavigationTests: XCTestCase {
    func testInvalidBoundsAndExpiredBudgetDoNotRead() {
        let node = AXUIElementCreateApplication(getpid())
        let size = CGSize(width: 400, height: 200)
        XCTAssertTrue(GlideAccessibility.windowNavigation(in: node, bounds: .zero, imageSize: size).isEmpty)
        XCTAssertTrue(GlideAccessibility.windowNavigation(in: node, bounds: CGRect(origin: .zero, size: size),
                                                          imageSize: size, budget: .zero).isEmpty)
    }

    /// Optional read-only integration test against a user-selected two-tab window.
    func testPeerViewIsExposedAlongsideSelection() throws {
        let env = ProcessInfo.processInfo.environment
        guard let id = env["GLIDE_NAV_APP"], let selected = env["GLIDE_NAV_SELECTED"],
              let peer = env["GLIDE_NAV_PEER"] else {
            throw XCTSkip("Set GLIDE_NAV_APP, GLIDE_NAV_SELECTED and GLIDE_NAV_PEER for live AX validation.")
        }
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: id).first)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        // Fixture discovery is independent of the navigation scan budget.
        AXUIElementSetMessagingTimeout(root, 1)
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &raw)
        XCTAssertEqual(status, .success)
        let windows = try XCTUnwrap(raw as? [AXUIElement])
        // A tab strip can omit a shared prefix that remains in the window title.
        let title = env["GLIDE_NAV_WINDOW"] ?? selected
        let window = try XCTUnwrap(windows.first { GlideAccessibility.attribute($0, kAXTitleAttribute) as? String == title })
        let bounds = try XCTUnwrap(GlideAccessibility.bounds(of: window))
        let controls = GlideAccessibility.windowNavigation(in: window, bounds: bounds, imageSize: bounds.size)
        XCTAssertTrue(controls.contains { $0.contains(String(reflecting: selected)) && $0.hasSuffix("[selected]") })
        XCTAssertTrue(controls.contains { $0.contains(String(reflecting: peer)) && !$0.hasSuffix("[selected]") })
    }
}
