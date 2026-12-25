import AppKit
import XCTest
import GlideKit
@testable import GlideMac

final class DialogEvidenceTests: XCTestCase {
    @MainActor func testPendingBranchAcrossBatches() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("delivery")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = MacAgentHost(includeImages: { false })
        let doc = root.appendingPathComponent("draft.txt")
        try Data().write(to: doc)
        let key = MacAgentHost.EditKey(pid: 77, window: 12, document: doc)
        host.submittedGoal = "Consult draft.txt. Put the archive in \(folder.path) as bundle.zip."
        host.pathGrant = GlidePathGrant.composerRequest(host.submittedGoal)
        XCTAssertTrue(host.pendingBranchConflict(for: key).isEmpty)
        let original = host.submittedGoal
        host.submittedGoal = "Write measurements into draft.txt. Put the archive in \(folder.path) as bundle.zip."
        XCTAssertEqual(host.pendingBranchConflict(for: key), ["bundle.zip"])
        host.submittedGoal = original
        host.savedInTurn[doc] = .init(url: doc, identity: key.identity, expectedText: "written", pid: 77, windowID: 12)
        XCTAssertEqual(host.pendingBranchConflict(for: key), ["bundle.zip"])
        host.savedInTurn.removeAll()
        host.recentInsertions[key] = "pending edit"
        XCTAssertEqual(host.pendingBranchConflict(for: key), ["bundle.zip"])
        let reopened = MacAgentHost.EditKey(pid: 78, window: 13, document: doc)
        XCTAssertEqual(host.pendingBranchConflict(for: reopened), ["bundle.zip"])
        XCTAssertEqual(host.pendingInsertion(for: reopened), "pending edit")
        host.clearPendingInsertion(for: reopened)
        XCTAssertTrue(host.pendingBranchConflict(for: key).isEmpty)
        host.recentInsertions[key] = "another edit"
        try FileManager.default.moveItem(at: doc, to: root.appendingPathComponent("old.txt"))
        try Data([1]).write(to: doc)
        let replacement = MacAgentHost.EditKey(pid: 77, window: 12, document: doc)
        XCTAssertTrue(host.pendingBranchConflict(for: replacement).isEmpty)
        XCTAssertTrue(host.recentInsertions.isEmpty)
        host.recentInsertions[replacement] = "replacement edit"
        await host.resetSession()
        XCTAssertTrue(host.recentInsertions.isEmpty)
    }

    @MainActor func testSelectedOutlineAndRowDescriptions() throws {
        let env = ProcessInfo.processInfo.environment
        guard let title = env["GLIDE_LIST_FIXTURE"], let bundle = env["GLIDE_LIST_APP"] else {
            throw XCTSkip("Requires a disposable selected outline with two fixture rows.")
        }
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let windows = try XCTUnwrap(GlideAccessibility.attribute(root, kAXWindowsAttribute) as? [AXUIElement])
        let window = try XCTUnwrap(windows.first)
        let host = MacAgentHost(includeImages: { false })
        host.submittedGoal = "Read " + title
        let target = MacAgentHost.ResolvedWindow(app: app, root: root, window: window,
            windowID: try XCTUnwrap(GlideAccessibility.windowID(for: window)), title: title,
            bounds: try XCTUnwrap(GlideAccessibility.bounds(of: window)))
        let text = host.extractAXSummary(for: target, frameTransform: nil, maxTextChars: 8000,
                                        includeControls: true, timeBudgetMS: 750)
        let lines = text.components(separatedBy: "\n")
        XCTAssertTrue(lines.contains { $0.contains("selected") && $0.contains(title) })
        for marker in ["North item", "South item"] {
            XCTAssertTrue(lines.contains { $0.contains(marker) && $0.contains("Row description:") })
        }
    }

    @MainActor func testWebTableFieldReadback() throws {
        let env = ProcessInfo.processInfo.environment
        guard let title = env["GLIDE_TABLE_FIXTURE"], let bundle = env["GLIDE_NAV_APP"] else {
            throw XCTSkip("Requires the disposable two-column browser fixture.")
        }
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let windows = try XCTUnwrap(GlideAccessibility.attribute(root, kAXWindowsAttribute) as? [AXUIElement])
        let window = try XCTUnwrap(windows.first { GlideAccessibility.attribute($0, kAXTitleAttribute) as? String == title })
        let target = MacAgentHost.ResolvedWindow(app: app, root: root, window: window,
            windowID: try XCTUnwrap(GlideAccessibility.windowID(for: window)), title: title,
            bounds: try XCTUnwrap(GlideAccessibility.bounds(of: window)))
        let host = MacAgentHost(includeImages: { false })
        host.submittedGoal = "What was the last service year and reservoir capacity?"
        let text = host.extractAXSummary(for: target, frameTransform: nil, maxTextChars: 8000,
                                        includeControls: false, timeBudgetMS: 750)
        XCTAssertTrue(text.contains(#""Last service" → "April 2034""#))
        XCTAssertFalse(text.contains(#""Last major service" →"#))
        if env["GLIDE_TABLE_UNITS"] == "1" {
            XCTAssertTrue(text.contains(#""Reservoir capacity" → "42" | Cell 3: "litres""#))
        }
        XCTAssertFalse(text.contains("SecretFixtureValue"))
    }

    @MainActor func testRequestedFieldPreservesWordBoundariesAndQualifiers() {
        let goal = "Show inspection date and last service year."
        XCTAssertTrue(MacAgentHost.requestedField("Inspection date:", in: goal))
        XCTAssertTrue(MacAgentHost.requestedField("Last Service", in: goal))
        XCTAssertFalse(MacAgentHost.requestedField("Last major service", in: goal))
        XCTAssertFalse(MacAgentHost.requestedField("Date", in: "Update this record"))
        XCTAssertFalse(MacAgentHost.requestedField("...", in: goal))
    }

    @MainActor func testRequestedRowKeepsThirdCellWithoutInterpretingIt() {
        let goal = "Read the reservoir capacity and inspection interval."
        XCTAssertEqual(MacAgentHost.requestedRow(["Reservoir capacity", "42", "litres"], in: goal),
                       #""Reservoir capacity" → "42" | Cell 3: "litres""#)
        XCTAssertEqual(MacAgentHost.requestedRow(["Inspection interval", "6 months", "seasonal only"], in: goal),
                       #""Inspection interval" → "6 months" | Cell 3: "seasonal only""#)
        XCTAssertNil(MacAgentHost.requestedRow(["Reservoir effective capacity", "42", "litres"], in: goal))
        XCTAssertNil(MacAgentHost.requestedRow(["Reservoir capacity", "42", ""], in: goal))
        XCTAssertNotNil(MacAgentHost.requestedRow(["Reservoir capacity", "42", "litres", "estimated"], in: goal))
    }

    @MainActor func testRejectedBatchCannotPoisonUnrelatedWindow() async throws {
        let host = MacAgentHost(includeImages: { false })
        host.modelOwnedCompletion = true
        host.evidence.observe(9)
        XCTAssertThrowsError(try host.checkSources([9, 12]))
        XCTAssertNoThrow(try host.checkSources([9]))
        XCTAssertThrowsError(try host.checkSources([12]))
        XCTAssertNoThrow(try host.checkSources([]))
        XCTAssertThrowsError(try host.checkSources([12]))
        host.evidence.observe(12)
        XCTAssertNoThrow(try host.checkSources([12]))
    }

    @MainActor func testSheetReadSatisfiesOnlyItsOwnSourceRequirement() async throws {
        let host = MacAgentHost(includeImages: { false })
        let element = AXUIElementCreateApplication(getpid())
        let parent = MacAgentHost.ResolvedWindow(app: .current, root: element, window: element,
                                                 windowID: 17, title: "Parent", bounds: .zero)
        // An ID in a title or in untrusted content cannot authorize an operation.
        let summary = "Dialog controls observed in window_id=42."
        host.recordContent(parent, text: summary, image: false)
        XCTAssertThrowsError(try host.checkSources([42]))
        host.recordContent(parent, text: summary, image: false, dialogID: 43)
        XCTAssertThrowsError(try host.checkSources([42]))
        host.recordContent(parent, text: summary, image: false, dialogID: 42)
        XCTAssertNoThrow(try host.checkSources([42]))
        XCTAssertThrowsError(try host.checkSources([17]))
    }
}
