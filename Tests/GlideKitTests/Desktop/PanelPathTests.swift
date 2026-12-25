import AppKit
import XCTest
@testable import GlideCore

final class PanelPathTests: XCTestCase {
    func testNestedFocusMustLeadToBoundDocument() {
        let nodes = (1...6).map { AXUIElementCreateApplication(pid_t($0)) }
        let roles = ["AXApplication", "AXWindow", "AXSheet", "AXSheet", "AXTextField", "AXWindow"]
        var secure = false
        var front = 3
        func read(_ element:AXUIElement, _ key:String) -> CFTypeRef? {
            guard let i = nodes.firstIndex(where:{CFEqual(element,$0)}) else {return nil}
            switch key {
            case kAXFocusedUIElementAttribute: return nodes[4]
            case kAXFocusedWindowAttribute: return nodes[front]
            case kAXRoleAttribute: return roles[i] as CFString
            case kAXSubroleAttribute where secure: return "AXSecureTextField" as CFString
            case kAXParentAttribute where i > 0: return nodes[i-1]
            default: return nil
            }
        }
        let path = GlideAccessibility.resolvePanel(in:nodes[0],document:nodes[1],read:read)
        XCTAssertTrue(path.map {CFEqual($0.sheet,nodes[3]) && CFEqual($0.field,nodes[4])} ?? false)
        XCTAssertEqual(path?.ancestors.count,1)
        XCTAssertTrue(path?.ancestors.first.map {CFEqual($0,nodes[2])} ?? false)
        XCTAssertNil(GlideAccessibility.resolvePanel(in:nodes[0],document:nodes[5],read:read))
        secure = true
        XCTAssertNil(GlideAccessibility.resolvePanel(in:nodes[0],document:nodes[1],read:read))
        secure = false
        front = 5
        XCTAssertNil(GlideAccessibility.resolvePanel(in:nodes[0],document:nodes[1],read:read))
    }
}
