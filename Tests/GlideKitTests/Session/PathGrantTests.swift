import XCTest
import GlideKit

final class PathGrantTests: XCTestCase {
    func testArchiveOptionRequiresOneVacantDestinationAndCurrentInputs() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let src = root.appendingPathComponent("drafts", isDirectory: true)
        let dst = root.appendingPathComponent("output", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        for folder in [src, dst] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let first = src.appendingPathComponent("a.md")
        let second = src.appendingPathComponent("b.md")
        let zip = dst.appendingPathComponent("bundle.zip")
        for file in [first, second] { try Data([1]).write(to: file) }
        let request = "Read a.md and b.md in \(src.path). Save a note in draft.txt. Put their archive in \(dst.path) as bundle.zip."
        let grant = GlidePathGrant.composerRequest(request)
        XCTAssertEqual(grant.archiveOption(afterInspecting: [first, second]), zip)
        let note = root.appendingPathComponent("draft.txt")
        XCTAssertTrue(grant.existingEditTarget(note, request: request))
        XCTAssertTrue(grant.existingEditTarget(note, request: "Update draft.txt in place."))
        XCTAssertFalse(grant.existingEditTarget(note, request: "Save my notes in draft.txt.old."))
        XCTAssertFalse(grant.existingEditTarget(note, request: "Read draft.txt and save a chart."))
        XCTAssertFalse(grant.existingEditTarget(note, request: "Duplicate draft.txt, then write changes to draft.txt."))
        XCTAssertEqual(grant.separateOutputs(for: note, request: request, folder: dst), ["bundle.zip"])
        XCTAssertTrue(grant.separateOutputs(for: note, request: request, folder: src).isEmpty)
        XCTAssertTrue(grant.separateOutputs(for: first, request: request).isEmpty)
        XCTAssertTrue(grant.separateOutputs(for: note, request: "Copy a draft.txtx").isEmpty)
        let copyRequest = request + " Copy draft.txt to " + dst.path + "/draft.txt."
        let paired = GlidePathGrant.composerRequest(copyRequest)
        XCTAssertTrue(paired.separateOutputs(for: note, request: copyRequest).isEmpty)
        XCTAssertFalse(grant.namesOutput(dst.appendingPathComponent("draft.txt")))
        XCTAssertNil(grant.archiveOption(afterInspecting: []))
        XCTAssertNil(grant.archiveOption(afterInspecting: [first, first]))
        XCTAssertNil(GlidePathGrant.composerRequest(request + " Save \(dst.path)/extra.zip.")
            .archiveOption(afterInspecting: [first]))
        try Data([2]).write(to: first, options: .atomic)
        XCTAssertNil(grant.archiveOption(afterInspecting: [first]))
        try Data([3]).write(to: zip)
        XCTAssertNil(grant.archiveOption(afterInspecting: [second]))
    }

    func testEditedInputRequiresExplicitCopyRelationship() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        defer { try? fm.removeItem(at: root) }
        for folder in [first, second] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let input = root.appendingPathComponent("draft.txt")
        try Data([1]).write(to: input)
        let sameName = first.appendingPathComponent("draft.txt")
        let other = second.appendingPathComponent("draft.txt")
        let renamed = second.appendingPathComponent("renamed.txt")
        let grant = GlidePathGrant(read: [input], create: [sameName, other, renamed])
        let request = "Edit \(input.path) in place. Create \(sameName.path) and \(other.path)."
        XCTAssertEqual(grant.separateOutputs(for: input, request: request, edited: true),
                       [sameName.path, other.path, "renamed.txt"].sorted())
        XCTAssertTrue(grant.separateOutputs(for: input, request: "Copy \(input.path) to \(renamed.path).", edited: true).isEmpty)
        XCTAssertEqual(grant.separateOutputs(for: input, request: "Copy \(input.path) to \(renamed.path).",
                                             folder: first, edited: true), ["draft.txt"])
    }

    func testNamedDocumentRequiresCurrentInputIdentity() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("item 1.pdf")
        let other = folder.appendingPathComponent("other.pdf")
        try Data([1]).write(to: file)
        try Data([2]).write(to: other)
        let grant = GlidePathGrant.composerRequest("Open 'item 1.pdf' in the folder " + folder.path)
        XCTAssertEqual(grant.namedDocument(file.path), file)
        XCTAssertEqual(grant.namedDocument(file.absoluteString), file)
        for bad in [other.path, "item 1.pdf", "file://remote" + file.path, file.absoluteString + "?query", folder.path] {
            XCTAssertNil(grant.namedDocument(bad))
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        XCTAssertNil(grant.namedDocument(file.path))
        try fm.moveItem(at: file, to: folder.appendingPathComponent("old.pdf"))
        try fm.moveItem(at: other, to: file)
        XCTAssertNil(grant.namedDocument(file.path))
    }

    func testCopyStatusSeparatesPanelIdentityAndDestination() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let original = root.appendingPathComponent("input.pdf")
        let output = root.appendingPathComponent("result.pdf")
        try Data([1]).write(to: original)
        let grant = GlidePathGrant(read: [original], create: [output])
        let pending = grant.copyStatus(original: original, active: nil, panel: "AXPopover", writableName: "input copy")
        for fact in ["AXPopover", "input copy", "No active document URL", "not observed"] {
            XCTAssertTrue(pending.contains(fact), pending)
        }
        XCTAssertTrue(grant.copyStatus(original: original, active: original, panel: nil, writableName: nil).contains("(original)"))
        try fm.copyItem(at: original, to: output)
        let saved = grant.copyStatus(original: original, active: output, panel: "AXSheet", writableName: nil)
        XCTAssertFalse(saved.contains("transition pending"))
        XCTAssertTrue(saved.contains("on disk at the requested destination"))
        let alias = root.appendingPathComponent("alias.pdf")
        try fm.linkItem(at: original, to: alias)
        let linked = grant.copyStatus(original: original, active: alias, panel: "AXPopover", writableName: nil)
        XCTAssertTrue(linked.contains("file unconfirmed"))
        XCTAssertFalse(linked.contains("different file"))
        for fact in ["AXSheet", "different file on disk", "exists"] { XCTAssertTrue(saved.contains(fact), saved) }
    }

    func testTrustedInputAndReplacement() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let src = root.appendingPathComponent("source.md")
        let other = root.appendingPathComponent("other.md")
        let dest = root.appendingPathComponent("result.zip")
        let link = root.appendingPathComponent("alias.md")
        try Data("one".utf8).write(to: src)
        try Data("two".utf8).write(to: other)
        try fm.createSymbolicLink(at: link, withDestinationURL: src)
        let grant = GlidePathGrant.composerRequest("Read source.md and alias.md in \(root.path). Save result.zip inside \(root.path).")
        XCTAssertTrue(grant.allowsRead(src))
        XCTAssertTrue(grant.allowsHandoff(from: root, to: src))
        XCTAssertFalse(grant.allowsHandoff(from: root.deletingLastPathComponent(), to: src))
        XCTAssertFalse(grant.allowsHandoff(from: root, to: other))
        XCTAssertEqual(GlidePathGrant().capabilitySummary(), "")
        let metadata = grant.capabilitySummary()
        XCTAssertTrue(metadata.contains(src.path))
        XCTAssertTrue(metadata.contains(dest.path))
        XCTAssertFalse(metadata.contains(other.path))
        XCTAssertFalse(metadata.contains(link.path))
        XCTAssertFalse(grant.allowsRead(other))
        XCTAssertFalse(grant.allowsRead(link))
        XCTAssertTrue(grant.namesOutput(dest))
        XCTAssertFalse(grant.namesOutput(src))
        XCTAssertFalse(grant.namesOutput(other))
        XCTAssertFalse(GlidePathGrant.composerRequest("Do not save result.zip inside \(root.path)").namesOutput(dest))
        XCTAssertTrue(GlidePathGrant.composerRequest("Save \(dest.path)").namesOutput(dest))
        let empty = root.appendingPathComponent("empty.txt")
        try Data().write(to: empty)
        let update = GlidePathGrant(read: [empty, link], folders: [link])
        XCTAssertTrue(update.allowsRead(empty))
        XCTAssertFalse(update.protectedOriginals.contains(link))
        XCTAssertFalse(update.baselineFolders.contains(link))
        try Data("completed".utf8).write(to: dest)
        let continued = GlidePathGrant(continuing: grant, adding: update)
        XCTAssertTrue(continued.namesOutput(dest))
        let status = continued.capabilitySummary(delivered: [dest])
        XCTAssertTrue(status.contains("Previously delivered"))
        XCTAssertTrue(status.contains(empty.path))
        XCTAssertFalse(status.contains("Output paths"))
        XCTAssertTrue(continued.allowsRead(empty))
        XCTAssertTrue(continued.allowsRead(src))
        try fm.removeItem(at: dest)
        try fm.moveItem(at: src, to: root.appendingPathComponent("original.md"))
        try fm.moveItem(at: other, to: src)
        XCTAssertFalse(grant.allowsRead(src))
        XCTAssertFalse(GlidePathGrant(continuing: continued, adding: GlidePathGrant(read: [src])).allowsRead(src))
        try fm.createSymbolicLink(at: dest, withDestinationURL: src)
        XCTAssertFalse(grant.namesOutput(dest))
    }
}

extension PathGrantTests {
    func testRenameOnlyOneNewBoundDuplicate() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("document.pdf")
        let copy = root.appendingPathComponent("document copy.pdf")
        let target = root.appendingPathComponent("final.pdf")
        let other = root.appendingPathComponent("other.pdf")
        try Data([1]).write(to: source)
        let grant = GlidePathGrant(read: [source], create: [target])
        let start = Date().addingTimeInterval(-1)
        try Data([2]).write(to: copy)
        let id = try GlideFileDelivery(createdFile: copy).fileIdentity
        func select(_ copies: Set<URL>, _ scope: GlidePathGrant, _ date: Date) -> GlideFileDelivery? {
            scope.renamedDuplicate(to: target, copies: copies, original: source, identity: id, since: date)
        }
        XCTAssertNil(select([source], grant, start))
        XCTAssertNil(select([copy, other], grant, start))
        XCTAssertNotNil(select([copy], GlidePathGrant(create: [target, other]), start))
        XCTAssertNil(select([copy], GlidePathGrant(create: [other]), start))
        XCTAssertNil(select([copy], grant, Date.distantFuture))
        let transfer = try XCTUnwrap(select([copy], grant, start))
        try Data([3]).write(to: target)
        XCTAssertThrowsError(try transfer.deliver(to: target))
        XCTAssertEqual(try Data(contentsOf: target), Data([3]))
        try fm.removeItem(at: target)
        try transfer.deliver(to: target)
        try transfer.deliver(to: target)
        XCTAssertEqual(try Data(contentsOf: target), Data([2]))
        XCTAssertEqual(try Data(contentsOf: source), Data([1]))
        try Data([4]).write(to: copy)
        XCTAssertNil(select([copy], grant, start))
    }
}

extension PathGrantTests {
    func testPendingNestedOutputRequiresCreatedFolderIdentity() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("NewDir")
        let output = folder.appendingPathComponent("result.txt")
        var grant = GlidePathGrant.composerRequest("Save \(output.path).")
        XCTAssertTrue(grant.hasPendingOutput(output))
        XCTAssertFalse(grant.namesOutput(output))
        XCTAssertFalse(grant.bindPendingOutput(output))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertTrue(grant.bindPendingOutput(output))
        XCTAssertTrue(grant.namesOutput(output))
        XCTAssertFalse(grant.hasPendingOutput(output))
        try fm.moveItem(at: folder, to: root.appendingPathComponent("old.txt"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(grant.namesOutput(output))
    }
}

extension PathGrantTests {
    func testDuplicateUsesBoundInputAndExclusiveOutput() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let input = dir.appendingPathComponent("source.txt")
        let copy = dir.appendingPathComponent("other.txt")
        let spare = dir.appendingPathComponent("spare.txt")
        let foreign = dir.appendingPathComponent("other.png")
        try Data([1]).write(to: input)
        let grant = GlidePathGrant(read: [input], create: [copy, spare, foreign])
        XCTAssertThrowsError(try grant.duplicate(input, to: foreign))
        XCTAssertThrowsError(try grant.duplicate(input, to: dir.appendingPathComponent("unrequested.txt")))
        let receipt = try grant.duplicate(input, to: copy)
        XCTAssertNotEqual(receipt.fileIdentity, grant.allowedReadFiles[input])
        XCTAssertEqual(try Data(contentsOf: copy), Data([1]))
        try Data([2]).write(to: copy)
        XCTAssertThrowsError(try grant.duplicate(input, to: copy))
        XCTAssertEqual(try Data(contentsOf: copy), Data([2]))
        XCTAssertEqual(try Data(contentsOf: input), Data([1]))
        try fm.moveItem(at: input, to: dir.appendingPathComponent("old.txt"))
        try Data([3]).write(to: input)
        XCTAssertThrowsError(try grant.duplicate(input, to: spare))
        XCTAssertFalse(fm.fileExists(atPath: spare.path))
    }
}

extension PathGrantTests {
    func testObservedCopyRemainsScopedAcrossFoldersAndReplacement() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("outputs", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let input = root.appendingPathComponent("June report.txt")
        let output = folder.appendingPathComponent("edition.txt")
        let other = folder.appendingPathComponent(input.lastPathComponent)
        let bytes = Data("example".utf8)
        try bytes.write(to: input)
        let grant = GlidePathGrant(create: [output])
        let request = "Copy June report.txt to \(output.path)"
        XCTAssertNil(grant.observedCopy(input, request: "Copy /elsewhere/June report.txt", documents: [input]))
        XCTAssertNil(grant.observedCopy(input, request: request, documents: [input,other]))
        let ticket = try XCTUnwrap(grant.observedCopy(input, request: request, documents: [input]))
        XCTAssertFalse(grant.allowsRead(input))
        XCTAssertThrowsError(try ticket.duplicate(input, documents: [input,other], to: output))
        XCTAssertThrowsError(try ticket.duplicate(input, documents: [input], to: other))
        _ = try ticket.duplicate(input, documents: [input], to: output)
        XCTAssertEqual(try Data(contentsOf: output), bytes)
        try Data("replacement".utf8).write(to: input, options: .atomic)
        XCTAssertFalse(ticket.matches(input, documents: [input]))
    }
}
