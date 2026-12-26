import XCTest
import GlideKit
@testable import GlideMac

final class ArchiveReadinessTests: XCTestCase {
    @MainActor func testConflictingOrAmbiguousFoldersCannotSupplyContext() async {
        let folder = URL(fileURLWithPath: "/tmp/one/records", isDirectory: true)
        let peer = URL(fileURLWithPath: "/tmp/two/records", isDirectory: true)
        XCTAssertFalse(MacAgentHost.folderIsOpen(folder, candidates: []))
        XCTAssertFalse(MacAgentHost.folderIsOpen(folder, candidates: [peer]))
        XCTAssertFalse(MacAgentHost.folderIsOpen(folder, candidates: [nil, nil]))
        XCTAssertTrue(MacAgentHost.folderIsOpen(folder, candidates: [nil]))
        XCTAssertTrue(MacAgentHost.folderIsOpen(folder, candidates: [peer, folder]))
    }

    @MainActor func testFreshGrantsAndVacantOutputRequiredForMethodReuse() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let inputs = ["roster.tsv", "rates.csv", "terms.rst"].map { dir.appendingPathComponent($0) }
        for file in inputs { try Data("unshared".utf8).write(to: file) }
        let output = dir.appendingPathComponent("export.zip")
        let grant = GlidePathGrant(read: Set(inputs), create: [output])
        func hint() -> String { MacAgentHost.inspectionHint(grant: grant, files: inputs, learned: true) }
        XCTAssertTrue(hint().contains("inspect_files"))
        XCTAssertTrue(hint().contains("archive_inputs"))
        XCTAssertTrue(hint().contains("previously"))
        XCTAssertFalse(hint().contains("unshared"))
        XCTAssertFalse(hint().contains(dir.path))
        try Data([1]).write(to: output)
        XCTAssertFalse(hint().contains("archive_inputs"))
        XCTAssertFalse(hint().contains("previously"))
        try fm.moveItem(at: inputs[1], to: dir.appendingPathComponent("old.csv"))
        try Data([2]).write(to: inputs[1])
        XCTAssertEqual(hint(), "")
    }

    func testOnlyVerifiedInspectionAndMatchingDeliveryTeachAMethod() {
        var methods = VerifiedMethods()
        let files = [URL(fileURLWithPath: "/tmp/alpha"), URL(fileURLWithPath: "/tmp/beta")]
        methods.recordArchive(inspected: Set(files), requested: files.reversed(), verified: true)
        XCTAssertTrue(methods.verifiedInspectionAndDelivery)
        for subset in [[], [files[0]], [files[0], files[0]]] {
            methods.recordArchive(inspected: Set(files), requested: subset, verified: true)
            XCTAssertFalse(methods.verifiedInspectionAndDelivery)
        }
        methods.recordArchive(inspected: Set(files), requested: files, verified: false)
        XCTAssertFalse(methods.verifiedInspectionAndDelivery)
    }
}
