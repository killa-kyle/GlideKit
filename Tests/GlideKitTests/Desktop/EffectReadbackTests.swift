import XCTest
import AppKit
import GlideKit
@testable import GlideMac

final class EffectReadbackTests: XCTestCase {
    func testEditingLastLineDoesNotProvePersistence() {
        let batch = TypingHistory.Entry(action: 3, text: "red label\nblue label\n", count: 1)
        XCTAssertTrue(batch.stillEditing("blue label"))
        XCTAssertFalse(batch.stillEditing(""))
        XCTAssertFalse(batch.stillEditing("label"))
        XCTAssertFalse(batch.stillEditing("red label"))
    }

    func testUnavailableIsNotUnchanged() {
        typealias Check = MacAgentHost.Readback
        XCTAssertEqual(Check.compare("sum 3", "sum 3"), .unchanged)
        XCTAssertEqual(Check.compare("sum 3", "sum 7"), .changed)
        for value in ["", "[Warning: unreadable]", "[Note: AX tree partially scanned]"] {
            XCTAssertEqual(Check.compare("sum 3", value), .unavailable)
        }
        XCTAssertEqual(Check.reconcile(text: .unchanged, pixels: nil, needsPixels: true), .unavailable)
        XCTAssertEqual(Check.reconcile(text: .unchanged, pixels: nil, needsPixels: false), .unchanged)
        XCTAssertEqual(Check.reconcile(text: nil, pixels: false, needsPixels: true), .unchanged)
        XCTAssertEqual(Check.reconcile(text: .changed, pixels: false, needsPixels: true), .changed)
    }

    @MainActor func testEquivalentEditsAndNavigation() throws {
        for json in [#"{"type":"key","key":"r","modifiers":["command"]}"#,
                     #"{"type":"menu","path":["Format","Rotate"]}"#,
                     #"{"type":"click_label","label":"Rotate"}"#,
                     #"{"type":"click","x":20,"y":41}"#, #"{"type":"drag"}"#] {
            let action = try JSONDecoder().decode(MacAgentHost.UIAction.self, from: Data(json.utf8))
            XCTAssertTrue(MacAgentHost.needsReadback(after: action, wasEdited: true, edited: true, bytesChanged: false))
            XCTAssertTrue(MacAgentHost.needsReadback(after: action, wasEdited: false, edited: false, bytesChanged: false))
            XCTAssertFalse(MacAgentHost.needsReadback(after: action, wasEdited: false, edited: true, bytesChanged: false))
            XCTAssertFalse(MacAgentHost.needsReadback(after: action, wasEdited: true, edited: true, bytesChanged: true))
        }
        for json in [#"{"type":"key","key":"c","modifiers":["command"]}"#, #"{"type":"scroll"}"#,
                     #"{"type":"menu","path":["File","Save"]}"#] {
            let action = try JSONDecoder().decode(MacAgentHost.UIAction.self, from: Data(json.utf8))
            XCTAssertFalse(MacAgentHost.needsReadback(after: action, wasEdited: false, edited: false, bytesChanged: false))
        }
    }

    @MainActor func testMissingWatcherRetiresOnlyAffectedFrame() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let title = env["GLIDE_TABLE_FIXTURE"], let bundle = env["GLIDE_NAV_APP"] else {
            throw XCTSkip("Requires a disposable browser fixture.")
        }
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let windows = try XCTUnwrap(GlideAccessibility.attribute(root, kAXWindowsAttribute) as? [AXUIElement])
        let window = try XCTUnwrap(windows.first { GlideAccessibility.attribute($0, kAXTitleAttribute) as? String == title })
        let target = MacAgentHost.ResolvedWindow(app: app, root: root, window: window,
            windowID: try XCTUnwrap(GlideAccessibility.windowID(for: window)), title: title,
            bounds: try XCTUnwrap(GlideAccessibility.bounds(of: window)))
        let host = MacAgentHost(includeImages: { true }, settingsValid: { true }, followOpenedDocuments: { true })
        defer { host.finishObservation() }
        let interruption = GlideInterruption()
        let ticket = interruption.ticket()
        func frame(_ id: String, windowID: CGWindowID) -> MacAgentHost.FrameTransform {
            .init(id: id, windowID: windowID, pid: app.processIdentifier, bounds: target.bounds,
                  imageWidth: target.bounds.width, imageHeight: target.bounds.height, document: host.documentURL(target))
        }
        let current = frame("current", windowID: target.windowID)
        host.frames.register(current)
        host.frames.register(frame("unrelated", windowID: target.windowID &+ 1))
        // A visual effect with no watcher cannot be confirmed through AX equality.
        let slot = MacAgentHost.ObservationSlot(.init(frame: current, target: target,
                                                     callID: "action", text: "", pictures: true))
        XCTAssertEqual(slot.scope.scanBudget(confirming: false), 100)
        XCTAssertEqual(slot.scope.scanBudget(confirming: true), 350)
        var documentScope = slot.scope
        documentScope.documentRead = true
        XCTAssertEqual(documentScope.scanBudget(confirming: true), 500)
        slot.confirmPixels = true
        host.observations.append(slot)
        let early = await host.changedObservations(for: ["action"], confirming: false, ticket: ticket)
        XCTAssertTrue(early.isEmpty)
        XCTAssertNotNil(host.frames["current"])
        let result = await host.changedObservations(for: ["action"], confirming: true, ticket: ticket)
        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(result.first?.requiresReplan == true)
        XCTAssertTrue(result.first?.observationRetired == true)
        XCTAssertTrue(result.first?.output.contains("could not be confirmed") == true)
        XCTAssertNil(host.frames["current"])
        XCTAssertNotNil(host.frames["unrelated"])
        XCTAssertTrue(host.observations.isEmpty)
        interruption.interrupt()
        let interrupted = await host.changedObservations(for: ["action"], confirming: true, ticket: ticket)
        XCTAssertTrue(interrupted.isEmpty)
    }
}

extension EffectReadbackTests {
    @MainActor func testDelayedEditorAndLostFocus() async throws {
        let mutation = try XCTUnwrap(GlideTextMutation(before: "", selection: NSRange(location: 0, length: 0), input: "green tea"))
        let token = GlideInterruption()
        let ticket = token.ticket()
        var values = ["green", "green tea"]
        let applied = try await MacAgentHost.confirmEdit(mutation, ticket: ticket) { values.removeFirst() }
        XCTAssertTrue(applied)
        var reads = 0
        let changed = try await MacAgentHost.confirmEdit(mutation, ticket: ticket) {
            reads += 1
            return nil
        }
        XCTAssertFalse(changed)
        XCTAssertEqual(reads, 1)
        do {
            _ = try await MacAgentHost.confirmEdit(mutation, ticket: ticket) {
                token.interrupt()
                return "green"
            }
            XCTFail("A cancelled edit must not continue.")
        } catch is CancellationError {}
    }

    @MainActor func testOnlyOwnedCopyCanUseMatchingDestination() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("output")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let original = root.appendingPathComponent("survey.pdf")
        let copy = root.appendingPathComponent("revised.pdf")
        let output = folder.appendingPathComponent("revised.pdf")
        try Data([1]).write(to: original)
        try Data([2]).write(to: copy)
        let host = MacAgentHost(includeImages: { false })
        host.pathGrant = GlidePathGrant(read: [original], create: [output])
        XCTAssertNil(host.placementForCopy(copy, owner: 73))
        host.createdCopies.insert(copy)
        host.copyOwners[copy] = 73
        host.copyOrigins[copy] = original
        host.copyIdentities[copy] = GlidePathGrant.regularID(copy)
        XCTAssertEqual(host.placementForCopy(copy, owner: 73, folder: folder), output)
        XCTAssertEqual(host.redundantBranchDestination(for: copy, owner: 73), output)
        XCTAssertNil(host.redundantBranchDestination(for: original, owner: 73))
        XCTAssertNil(host.redundantBranchDestination(for: copy, owner: 74))
        host.pathGrant = GlidePathGrant(read: [original], create: [output, folder.appendingPathComponent("other.pdf")])
        XCTAssertNil(host.redundantBranchDestination(for: copy, owner: 73))
        host.pathGrant = GlidePathGrant(read: [original], create: [output])
        XCTAssertNil(host.placementForCopy(copy, owner: 74))
        XCTAssertNil(host.placementForCopy(copy, owner: 73, folder: root))
        try fm.moveItem(at: copy, to: root.appendingPathComponent("old.pdf"))
        try Data([3]).write(to: copy)
        XCTAssertNil(host.redundantBranchDestination(for: copy, owner: 73))
        XCTAssertNil(host.placementForCopy(copy, owner: 73))
    }
}
