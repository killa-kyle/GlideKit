import XCTest
@testable import GlideMac
@testable import GlideCore

final class FileDeliveryTests: XCTestCase {
    func testDeliveryAndLostReceipt() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let folder = base.appendingPathComponent("New Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let from = base.appendingPathComponent("Origin.txt"), to = folder.appendingPathComponent("Result.txt")
        try Data("content".utf8).write(to: from)
        let move = try GlideFileDelivery(createdFile: from)
        try move.deliver(to: to)
        try move.deliver(to: to)
        XCTAssertEqual(try Data(contentsOf: to), Data("content".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: from.path))
    }

    func testConflictAndReplacedSource() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let from = base.appendingPathComponent("New.txt"), to = base.appendingPathComponent("Original.txt")
        try Data([1]).write(to: from)
        try Data([2]).write(to: to)
        let move = try GlideFileDelivery(createdFile: from)
        XCTAssertThrowsError(try move.deliver(to: to))
        XCTAssertEqual(try Data(contentsOf: to), Data([2]))
        try FileManager.default.moveItem(at: from, to: base.appendingPathComponent("Elsewhere.txt"))
        try Data([3]).write(to: from)
        XCTAssertThrowsError(try move.deliver(to: base.appendingPathComponent("Other.txt")))
        let link = base.appendingPathComponent("Link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: from)
        XCTAssertThrowsError(try GlideFileDelivery(createdFile: link))
    }
}

extension FileDeliveryTests {
    func testEachOutputHasItsOwnDestination() {
        let folder = URL(fileURLWithPath: "/work/Final v2", isDirectory: true)
        let output = folder.appendingPathComponent("diagram.png")
        let goal = "Save draft.txt. Put the copy in /work/Final v2 as diagram.png."
        XCTAssertTrue(GlideFileDelivery.namesDestination(output, in: goal))
        XCTAssertFalse(GlideFileDelivery.namesDestination(folder.appendingPathComponent("draft.txt"), in: goal))
        XCTAssertTrue(GlideFileDelivery.namesDestination(output, in: "Save diagram.png inside /work/Final v2."))
        XCTAssertTrue(GlideFileDelivery.namesDestination(output, in: "Export to /work/Final v2/diagram.png"))
        XCTAssertFalse(GlideFileDelivery.namesDestination(output, in: "Export to /work/Final v2/diagram.png.bak"))
        XCTAssertFalse(GlideFileDelivery.namesDestination(output, in: "Export otherdiagram.png to /work/Final v2"))
    }

    func testExplicitDirectoriesAndBaselineIgnorePreExistingAndSymlinks() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let src = base.appendingPathComponent("source")
        let dst = base.appendingPathComponent("delivery")
        let link = base.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: src)
        let existing = src.appendingPathComponent("Old.zip")
        try Data("prior".utf8).write(to: existing)
        defer { try? FileManager.default.removeItem(at: base) }

        let goal = "Inspect \(src.path) and put output in \(dst.path). Ignore \(link.path) and \(existing.path) and /nonexistent/path."
        let dirs = GlideFileDelivery.explicitDirectories(in: goal)
        XCTAssertEqual(Set(dirs.map(\.path)), Set([src.path, dst.path]))

        let baseline = try XCTUnwrap(GlideFileDelivery.directoryBaseline(src))
        let oldDelivery = try GlideFileDelivery(createdFile: existing)
        XCTAssertTrue(baseline.contains(oldDelivery.fileIdentity))

        // Unreadable/non-existent directory returns nil, distinct from an empty directory.
        XCTAssertNil(GlideFileDelivery.directoryBaseline(base.appendingPathComponent("missing-dir")))
        let emptyDir = base.appendingPathComponent("empty-dir")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        XCTAssertEqual(GlideFileDelivery.directoryBaseline(emptyDir), [])

        let created = src.appendingPathComponent("Archive.zip")
        try Data("fresh".utf8).write(to: created)
        let newDelivery = try GlideFileDelivery(createdFile: created)
        XCTAssertFalse(baseline.contains(newDelivery.fileIdentity))
    }

    func testArchiveVerificationChecksExactEntriesContentAndIntegrity() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let src = base.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let a = src.appendingPathComponent("README.md")
        let b = src.appendingPathComponent("LICENSE")
        let extra = src.appendingPathComponent("EXTRA.txt")
        try Data("Hello Glide\n".utf8).write(to: a)
        try Data("MIT License 2026\n".utf8).write(to: b)
        try Data("Not requested\n".utf8).write(to: extra)

        func makeZip(_ dest: URL, files: [String]) throws {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            proc.currentDirectoryURL = src
            proc.arguments = ["-q", dest.path] + files
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0)
        }

        let exact = src.appendingPathComponent("Archive.zip")
        try makeZip(exact, files: ["README.md", "LICENSE"])
        XCTAssertNotNil(GlideFileDelivery.inspectArchiveEntries(exact), "entries")
        XCTAssertNotNil(GlideFileDelivery.fileChecksum(a), "crc a")
        XCTAssertNotNil(GlideFileDelivery.fileChecksum(b), "crc b")
        XCTAssertTrue(GlideFileDelivery.testArchiveIntegrity(exact), "integrity")
        XCTAssertTrue(GlideFileDelivery.verifyArchive(exact, matchesInputs: [a, b]))

        let receipt = try MacAgentHost.archiveReceipt(at: exact, inputs: [a, b])
        XCTAssertTrue(receipt.contains("Exactly 2"))
        XCTAssertTrue(receipt.contains("Compression already completed"))
        XCTAssertThrowsError(try MacAgentHost.archiveReceipt(at: exact, inputs: [a, b, extra]))

        // Finder-style archive with __MACOSX metadata (via ditto) also verifies cleanly.
        let finderStyle = base.appendingPathComponent("FinderStyle.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--sequesterRsrc", src.path, finderStyle.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)
        XCTAssertTrue(GlideFileDelivery.verifyArchive(finderStyle, matchesInputs: [a, b, extra, exact]))
        // Missing input fails.
        XCTAssertFalse(GlideFileDelivery.verifyArchive(exact, matchesInputs: [a]))
        // Extra required input fails.
        XCTAssertFalse(GlideFileDelivery.verifyArchive(exact, matchesInputs: [a, b, extra]))

        // Archive containing an extra unrequested file fails.
        let superset = src.appendingPathComponent("Superset.zip")
        try makeZip(superset, files: ["README.md", "LICENSE", "EXTRA.txt"])
        XCTAssertFalse(GlideFileDelivery.verifyArchive(superset, matchesInputs: [a, b]))

        // Modified source bytes after archiving fail CRC/size verification.
        try Data("Tampered Glide\n".utf8).write(to: a)
        XCTAssertThrowsError(try MacAgentHost.archiveReceipt(at: exact, inputs: [a, b]))
        XCTAssertFalse(GlideFileDelivery.verifyArchive(exact, matchesInputs: [a, b]))

        // Corrupt non-ZIP data fails.
        let corrupt = src.appendingPathComponent("Corrupt.zip")
        try Data("not a zip archive at all".utf8).write(to: corrupt)
        XCTAssertNil(GlideFileDelivery.inspectArchiveEntries(corrupt))
        XCTAssertFalse(GlideFileDelivery.verifyArchive(corrupt, matchesInputs: [a, b]))
    }

    func testUntriedDeliveryRoutesPreserveConfirmedScopeAndStopOnceAttemptedOrPresent() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let src = base.appendingPathComponent("source")
        let dst = base.appendingPathComponent("delivery")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let a = src.appendingPathComponent("README.md")
        let b = src.appendingPathComponent("LICENSE")
        try Data("r".utf8).write(to: a)
        try Data("l".utf8).write(to: b)

        let zipOut = dst.appendingPathComponent("Handoff.zip")
        let unconfirmed = dst.appendingPathComponent("Notes.txt")
        let goal = "Read README.md and LICENSE in \(src.path). Put a ZIP in \(dst.path) as Handoff.zip."

        // Confirmed missing ZIP with inspected inputs offers deliver_file with exact inputs; unconfirmed sibling is ignored.
        XCTAssertEqual(GlideFileDelivery.explicitMissingDestinations(in: goal), [zipOut.standardizedFileURL])
        let routes = GlideFileDelivery.untriedDeliveryRoutes(
            destinations: [zipOut, unconfirmed],
            attempted: [],
            goal: goal,
            readyArchiveCount: 0,
            readyCopyNames: [],
            inspectedByFolder: [src: [a, b]]
        )
        XCTAssertEqual(routes.count, 1)
        XCTAssertEqual(routes[0].destination, zipOut.standardizedFileURL)
        XCTAssertFalse(routes[0].hasReadyArtifact)
        XCTAssertEqual(routes[0].suggestedInputs, [b, a].sorted { $0.path < $1.path })
        XCTAssertTrue(routes[0].guidance.contains("deliver_file"))

        // Once an archive already exists from this turn, offers empty archive_inputs.
        let readyRoutes = GlideFileDelivery.untriedDeliveryRoutes(
            destinations: [zipOut],
            attempted: [],
            goal: goal,
            readyArchiveCount: 1,
            readyCopyNames: [],
            inspectedByFolder: [src: [a, b]]
        )
        XCTAssertEqual(readyRoutes.count, 1)
        XCTAssertTrue(readyRoutes[0].hasReadyArtifact)
        XCTAssertTrue(readyRoutes[0].guidance.contains("archive_inputs: []"))

        // Once attempted, never loops pretending it is untried.
        XCTAssertTrue(GlideFileDelivery.untriedDeliveryRoutes(
            destinations: [zipOut],
            attempted: [zipOut.standardizedFileURL],
            goal: goal,
            readyArchiveCount: 0,
            readyCopyNames: [],
            inspectedByFolder: [src: [a, b]]
        ).isEmpty)

        // Once destination file already exists on disk, never synthesizes extra output.
        try Data("zip".utf8).write(to: zipOut)
        XCTAssertTrue(GlideFileDelivery.untriedDeliveryRoutes(
            destinations: [zipOut],
            attempted: [],
            goal: goal,
            readyArchiveCount: 0,
            readyCopyNames: [],
            inspectedByFolder: [src: [a, b]]
        ).isEmpty)

        // Predispatch gate blocks speculative Finder mutations when a grounded
        // route exists, while preserving read-only/dismissal actions and ungrounded routes.
        let grounded = routes[0]
        XCTAssertTrue(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "key", key: "n", modifiers: ["command", "shift"], route: grounded))
        XCTAssertTrue(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "key", key: "g", modifiers: ["command", "shift"], route: grounded))
        XCTAssertTrue(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "key", key: "l", modifiers: ["command"], route: grounded))
        XCTAssertTrue(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "key", key: "return", modifiers: [], route: grounded))
        XCTAssertTrue(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "key", key: "delete", modifiers: [], route: grounded))
        XCTAssertTrue(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "type", route: grounded))
        XCTAssertFalse(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "key", key: "escape", modifiers: [], route: grounded))
        XCTAssertFalse(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "key", key: "o", modifiers: ["command"], route: grounded))
        XCTAssertFalse(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "menu", menuPath: ["File", "Compress 2 Items"], route: grounded))
        // Once an archive is already ready, even a second Compress is gated.
        XCTAssertTrue(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "menu", menuPath: ["File", "Compress 2 Items"], route: readyRoutes[0]))
        // An ungrounded route never blocks normal Finder actions.
        let ungrounded = GlideFileDelivery.PendingDeliveryRoute(destination: zipOut, folder: dst, isArchive: true, hasReadyArtifact: false, suggestedInputs: [])
        XCTAssertFalse(GlideFileDelivery.blocksSpeculativeFinderMutation(actionType: "key", key: "n", modifiers: ["command", "shift"], route: ungrounded))
    }
}
