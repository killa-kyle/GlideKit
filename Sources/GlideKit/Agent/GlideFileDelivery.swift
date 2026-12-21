import Foundation
import Darwin
import zlib

/// A same-volume handoff of a host-verified output. Only the host can establish
/// provenance. Never construct this ticket from a model-supplied source path.
public struct GlideFileDelivery: Sendable {
    public enum Failure: Error { case invalidSource, destinationUnavailable, changed, unverified }
    public struct FileIdentity: Hashable, Sendable {
        public let device: dev_t
        public let inode: ino_t
        public init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }
    public struct ArchiveEntry: Equatable, Sendable {
        public let name: String
        public let size: UInt32
        public let crc32: UInt32
        public init(name: String, size: UInt32, crc32: UInt32) {
            self.name = name
            self.size = size
            self.crc32 = crc32
        }
    }
    public let source: URL
    public let fileIdentity: FileIdentity
    private let parent: FileIdentity

    public init(createdFile: URL) throws {
        guard createdFile.isFileURL, createdFile.host?.isEmpty != false,
              createdFile.standardizedFileURL.path == createdFile.path else { throw Failure.invalidSource }
        let directory = try Self.directory(createdFile.deletingLastPathComponent())
        defer { close(directory.fd) }
        guard let file = Self.regular(directory.fd, createdFile.lastPathComponent) else { throw Failure.invalidSource }
        source = createdFile
        fileIdentity = file
        parent = directory.id
    }

    private static func directory(_ folder: URL) throws -> (fd: Int32, id: FileIdentity) {
        guard folder.path != "/", folder.standardizedFileURL.path == folder.path,
              folder.resolvingSymlinksInPath().path == folder.path else { throw Failure.destinationUnavailable }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.destinationUnavailable }
        var info = stat()
        guard fstat(fd, &info) == 0 else { close(fd); throw Failure.changed }
        return (fd, FileIdentity(info))
    }

    private static func regular(_ fd: Int32, _ name: String) -> FileIdentity? {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size > 0 else { return nil }
        return FileIdentity(info)
    }

    /// Snapshot regular-file identities already present in an explicitly named
    /// directory before a turn mutates anything, so pre-existing files are never
    /// mistaken for turn-created artifacts. Returns `nil` when the directory
    /// cannot be read cleanly, distinguishing an unreadable baseline from an
    /// empty directory.
    public static func directoryBaseline(_ folder: URL) -> Set<FileIdentity>? {
        guard let dir = try? directory(folder) else { return nil }
        defer { close(dir.fd) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        var result = Set<FileIdentity>()
        for name in names {
            if let id = regular(dir.fd, name) { result.insert(id) }
        }
        return result
    }

    /// Exclusive rename preserves metadata. A missing acknowledgement can be
    /// recovered by checking both directory entries without replaying the move.
    public func deliver(to target: URL) throws {
        guard target.isFileURL, target.host?.isEmpty != false,
              target.standardizedFileURL.path == target.path,
              source.pathExtension.lowercased() == target.pathExtension.lowercased() else {
            throw Failure.destinationUnavailable
        }
        let from = try Self.directory(source.deletingLastPathComponent())
        defer { close(from.fd) }
        let to = try Self.directory(target.deletingLastPathComponent())
        defer { close(to.fd) }
        guard from.id == parent, to.id.device == parent.device else { throw Failure.changed }
        let old = source.lastPathComponent, new = target.lastPathComponent
        if Self.regular(to.fd, new) != fileIdentity {
            guard Self.regular(from.fd, old) == fileIdentity else { throw Failure.changed }
            guard renameatx_np(from.fd, old, to.fd, new, UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.destinationUnavailable
            }
        }
        var info = stat()
        guard Self.regular(to.fd, new) == fileIdentity,
              source.path == target.path || (fstatat(from.fd, old, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT),
              try Self.confirm(target, fileIdentity) else { throw Failure.unverified }
    }

    private static func confirm(_ target: URL, _ identity: FileIdentity) throws -> Bool {
        try GlideFileDelivery(createdFile: target).fileIdentity == identity
    }
}

public extension GlideFileDelivery {
    /// A turn can name many sources and outputs. Independent substring matches
    /// must not assign one document's location to another document.
    static func namesDestination(_ output: URL, in goal: String) -> Bool {
        guard output.isFileURL, output.path == output.standardizedFileURL.path,
              output.deletingLastPathComponent().path != "/", !output.lastPathComponent.hasPrefix(".")
        else { return false }
        let folder = NSRegularExpression.escapedPattern(for: output.deletingLastPathComponent().path)
        let name = NSRegularExpression.escapedPattern(for: output.lastPathComponent)
        let space = #"[\s"'“”‘’\x60]+"#
        let prefix = #"(?<![\w./-])"#
        let end = #"(?![\w/-]|\.[\w])"#
        let forms = [
            folder + "/" + name,
            name + space + "(?i:in|into|inside|under|to|at)" + space + folder + "/?",
            folder + "/?" + space + "(?i:as|named|called)" + space + name
        ]
        return forms.contains { goal.range(of: prefix + $0 + end, options: .regularExpression) != nil }
    }

    /// Extract only real, non-symlink existing directories explicitly written as
    /// absolute paths in the user's goal. Never probes arbitrary locations.
    static func explicitDirectories(in goal: String) -> [URL] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w./-])(?:/[^\s"'“”‘’\x60,;!?()<>]+)+"#) else {
            return []
        }
        let range = NSRange(goal.startIndex..., in: goal)
        var found = [URL]()
        var seen = Set<String>()
        for match in regex.matches(in: goal, range: range) {
            guard let swiftRange = Range(match.range, in: goal) else { continue }
            var candidate = String(goal[swiftRange])
            while candidate.count > 1 && [".", ":", "/", ")", "]"].contains(where: { candidate.hasSuffix($0) }) {
                candidate.removeLast()
            }
            guard candidate.hasPrefix("/"), candidate != "/" else { continue }
            let url = URL(fileURLWithPath: candidate, isDirectory: true).standardizedFileURL
            guard url.path == candidate,
                  !url.pathComponents.contains(where: { $0.hasPrefix(".") }),
                  url.resolvingSymlinksInPath().path == candidate,
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  seen.insert(candidate).inserted else { continue }
            found.append(url)
        }
        return found
    }

    /// Inspect a small regular ZIP file's Central Directory without extracting.
    /// Rejects encrypted entries, symlinks, path traversal, duplicates, and
    /// oversized archives. Ignores macOS AppleDouble (`__MACOSX/`) and `.DS_Store`.
    static func inspectArchiveEntries(_ archive: URL, maxArchiveBytes: Int = 32 * 1024 * 1024,
                                      maxUncompressedBytes: UInt64 = 64 * 1024 * 1024) -> [ArchiveEntry]? {
        guard archive.isFileURL, archive.standardizedFileURL.path == archive.path,
              archive.resolvingSymlinksInPath().path == archive.path,
              let dir = try? directory(archive.deletingLastPathComponent()) else { return nil }
        defer { close(dir.fd) }
        let fd = openat(dir.fd, archive.lastPathComponent, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size >= 22, info.st_size <= maxArchiveBytes,
              let data = try? handle.read(upToCount: maxArchiveBytes + 1),
              data.count == Int(info.st_size) else { return nil }

        func u16(_ offset: Int) -> UInt16 {
            UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> UInt32 {
            UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
        }

        // Locate End of Central Directory (EOCD) signature 0x06054b50 from end.
        let minEOCD = max(0, data.count - 65_557)
        var eocdOffset: Int?
        var scan = data.count - 22
        while scan >= minEOCD {
            if u32(scan) == 0x0605_4b50 {
                let commentLen = Int(u16(scan + 20))
                if scan + 22 + commentLen == data.count {
                    eocdOffset = scan
                    break
                }
            }
            scan -= 1
        }
        guard let eocd = eocdOffset else { return nil }
        let diskNo = u16(eocd + 4)
        let cdDisk = u16(eocd + 6)
        let totalEntries = Int(u16(eocd + 10))
        let cdSize = Int(u32(eocd + 12))
        let cdOffset = Int(u32(eocd + 16))
        guard diskNo == 0, cdDisk == 0, totalEntries > 0, totalEntries <= 256,
              cdOffset >= 0, cdSize > 0, cdOffset + cdSize <= eocd else { return nil }

        var entries = [ArchiveEntry]()
        var seenNames = Set<String>()
        var totalUncompressed: UInt64 = 0
        var cursor = cdOffset
        for _ in 0..<totalEntries {
            guard cursor + 46 <= cdOffset + cdSize, u32(cursor) == 0x0201_4b50 else { return nil }
            let flags = u16(cursor + 8)
            let method = u16(cursor + 10)
            let crc = u32(cursor + 16)
            let uncompressed = u32(cursor + 24)
            let nameLen = Int(u16(cursor + 28))
            let extraLen = Int(u16(cursor + 30))
            let commentLen = Int(u16(cursor + 32))
            let externalAttr = u32(cursor + 38)
            let nameStart = cursor + 46
            let next = nameStart + nameLen + extraLen + commentLen
            guard next <= cdOffset + cdSize, nameLen > 0,
                  let rawName = String(bytes: data[nameStart..<(nameStart + nameLen)], encoding: .utf8) else {
                return nil
            }
            cursor = next

            // Reject encrypted entries, unsupported methods, or zip64 sentinel sizes.
            guard (flags & 0x0001) == 0, method == 0 || method == 8,
                  uncompressed != UInt32.max else { return nil }
            // Reject symlinks encoded in Unix mode bits.
            let unixMode = (externalAttr >> 16) & 0xF000
            if unixMode == UInt32(S_IFLNK) { return nil }

            if rawName.hasPrefix("__MACOSX/") || rawName == "__MACOSX" { continue }
            if rawName.hasSuffix("/") { continue }
            guard !rawName.hasPrefix("/"), !rawName.contains(".."), !rawName.contains("\\") else { return nil }
            let cleanName = rawName
            if cleanName == ".DS_Store" || cleanName.hasSuffix("/.DS_Store") { continue }
            // Require flat filenames for single-folder file handoffs.
            guard !cleanName.contains("/") else { return nil }
            totalUncompressed &+= UInt64(uncompressed)
            guard totalUncompressed <= maxUncompressedBytes, seenNames.insert(cleanName).inserted else { return nil }
            entries.append(ArchiveEntry(name: cleanName, size: uncompressed, crc32: crc))
        }
        guard cursor == cdOffset + cdSize, !entries.isEmpty else { return nil }
        return entries.sorted { $0.name < $1.name }
    }

    /// Compute size and CRC32 of a regular, non-symlink file on disk.
    static func fileChecksum(_ file: URL, maxBytes: Int = 32 * 1024 * 1024) -> (size: UInt32, crc32: UInt32)? {
        guard file.isFileURL, file.standardizedFileURL.path == file.path,
              file.resolvingSymlinksInPath().path == file.path,
              let dir = try? directory(file.deletingLastPathComponent()) else { return nil }
        defer { close(dir.fd) }
        let fd = openat(dir.fd, file.lastPathComponent, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= maxBytes else { return nil }
        var crc = zlib.crc32(0, nil, 0)
        var total = 0
        while let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty {
            total += chunk.count
            if total > maxBytes { return nil }
            chunk.withUnsafeBytes { ptr in
                guard let base = ptr.bindMemory(to: Bytef.self).baseAddress else { return }
                crc = zlib.crc32(crc, base, uInt(chunk.count))
            }
        }
        guard total == Int(info.st_size) else { return nil }
        return (UInt32(total), UInt32(truncatingIfNeeded: crc))
    }

    /// Verify that `archive` is a valid ZIP whose non-metadata entries match the
    /// exact filenames, byte sizes, and CRC32 checksums of `inputs`, and passes
    /// stream integrity verification.
    static func verifyArchive(_ archive: URL, matchesInputs inputs: [URL]) -> Bool {
        guard !inputs.isEmpty, let entries = inspectArchiveEntries(archive),
              entries.count == inputs.count else { return false }
        var expected = [ArchiveEntry]()
        expected.reserveCapacity(inputs.count)
        for file in inputs {
            guard let sum = fileChecksum(file) else { return false }
            expected.append(ArchiveEntry(name: file.lastPathComponent, size: sum.size, crc32: sum.crc32))
        }
        expected.sort { $0.name < $1.name }
        guard entries == expected else { return false }
        return testArchiveIntegrity(archive)
    }

    /// Verify that a ZIP archive's compressed streams extract cleanly without errors.
    static func testArchiveIntegrity(_ archive: URL) -> Bool {
        guard archive.isFileURL, archive.standardizedFileURL.path == archive.path,
              archive.resolvingSymlinksInPath().path == archive.path else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = ["-tq", archive.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Describes a confirmed user-supplied output that has not yet been
    /// delivered and still has an untried supported `deliver_file` route.
    struct PendingDeliveryRoute: Equatable, Sendable {
        public let destination: URL
        public let folder: URL
        public let isArchive: Bool
        public let hasReadyArtifact: Bool
        public let suggestedInputs: [URL]

        public init(destination: URL, folder: URL, isArchive: Bool, hasReadyArtifact: Bool, suggestedInputs: [URL]) {
            self.destination = destination
            self.folder = folder
            self.isArchive = isArchive
            self.hasReadyArtifact = hasReadyArtifact
            self.suggestedInputs = suggestedInputs
        }

        public var guidance: String {
            if isArchive {
                if hasReadyArtifact {
                    return "Confirmed user destination \(destination.path) already has an existing folder (\(folder.path)) and a verified archive from this turn. Call deliver_file(destination: \(String(reflecting: destination.path)), archive_inputs: []) directly instead of navigating dialogs or asking to confirm the destination."
                }
                if !suggestedInputs.isEmpty {
                    let list = "[" + suggestedInputs.map { String(reflecting: $0.path) }.joined(separator: ", ") + "]"
                    return "Confirmed user destination \(destination.path) already has an existing folder (\(folder.path)) — do not ask the user to confirm it or navigate Finder's Go to Folder dialog. Call deliver_file(destination: \(String(reflecting: destination.path)), archive_inputs: \(list)) directly to create and place the verified archive."
                }
                return "Confirmed user destination \(destination.path) already has an existing folder (\(folder.path)) — do not ask the user to confirm it or navigate Finder dialogs. Call deliver_file(destination: \(String(reflecting: destination.path)), archive_inputs: [exact named file paths]) directly."
            }
            if hasReadyArtifact {
                return "Confirmed user destination \(destination.path) already has an existing folder (\(folder.path)). Ensure remaining edits to \(destination.lastPathComponent) are saved, then call deliver_file(destination: \(String(reflecting: destination.path)), archive_inputs: []) directly instead of using Move or Go to Folder dialogs."
            }
            return "Confirmed user destination \(destination.path) already has an existing folder (\(folder.path)) — do not ask the user to confirm it. Save the separate copy as \(destination.lastPathComponent), then call deliver_file(destination: \(String(reflecting: destination.path)), archive_inputs: []) directly."
        }
    }

    /// Extract confirmed user-supplied output paths (existing real directory +
    /// explicitly paired filename) that do not yet exist on disk. Ignores
    /// explicitly negated destinations (e.g. "do not save X in /dir").
    static func explicitMissingDestinations(in goal: String) -> Set<URL> {
        let dirs = explicitDirectories(in: goal)
        guard !dirs.isEmpty else { return [] }
        let namePattern = #"[A-Za-z0-9][A-Za-z0-9._-]{0,120}\.[A-Za-z0-9]{1,10}"#
        let space = #"[\s"'“”‘’\x60]+"#
        let negation = try? NSRegularExpression(pattern: #"(?i)\b(?:don['’]?t|do\s+not|never|without)\b[^.!?\n]{0,40}$"#)
        var found = Set<URL>()
        for dir in dirs {
            let escapedDir = NSRegularExpression.escapedPattern(for: dir.path)
            let patterns = [
                escapedDir + "/(" + namePattern + #")(?![\w/-]|\.[\w])"#,
                #"(?<![\w./-])("# + namePattern + ")" + space + #"(?i:in|into|inside|under|to|at)"# + space + escapedDir + #"/?(?![\w/-]|\.[\w])"#,
                escapedDir + "/?" + space + #"(?i:as|named|called)"# + space + "(" + namePattern + #")(?![\w/-]|\.[\w])"#
            ]
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
                let range = NSRange(goal.startIndex..., in: goal)
                for match in regex.matches(in: goal, range: range) where match.numberOfRanges >= 2 {
                    guard let fullRange = Range(match.range, in: goal),
                          let r = Range(match.range(at: 1), in: goal) else { continue }
                    let prefixStart = goal.index(fullRange.lowerBound, offsetBy: -48, limitedBy: goal.startIndex) ?? goal.startIndex
                    let preceding = String(goal[prefixStart..<fullRange.lowerBound])
                    if let negation,
                       negation.firstMatch(in: preceding, range: NSRange(preceding.startIndex..., in: preceding)) != nil {
                        continue
                    }
                    let name = String(goal[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { continue }
                    let output = dir.appendingPathComponent(name, isDirectory: false).standardizedFileURL
                    guard namesDestination(output, in: goal),
                          !FileManager.default.fileExists(atPath: output.path) else { continue }
                    found.insert(output)
                }
            }
        }
        return found
    }

    /// Extract existing regular files explicitly written as full absolute paths
    /// in the user's goal (for binding original identity without basename guessing).
    static func explicitExistingFiles(in goal: String) -> [URL] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w./-])(?:/[^\s"'“”‘’\x60,;!?()<>]+)+"#) else {
            return []
        }
        let range = NSRange(goal.startIndex..., in: goal)
        var found = [URL]()
        var seen = Set<String>()
        for match in regex.matches(in: goal, range: range) {
            guard let swiftRange = Range(match.range, in: goal) else { continue }
            var candidate = String(goal[swiftRange])
            while candidate.count > 1 && [".", ":", ")", "]"].contains(where: { candidate.hasSuffix($0) }) {
                candidate.removeLast()
            }
            guard candidate.hasPrefix("/"), candidate != "/" else { continue }
            let url = URL(fileURLWithPath: candidate, isDirectory: false).standardizedFileURL
            guard url.path == candidate,
                  !url.pathComponents.contains(where: { $0.hasPrefix(".") }),
                  url.resolvingSymlinksInPath().path == candidate,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  seen.insert(candidate).inserted else { continue }
            found.append(url)
        }
        return found
    }

    /// Evaluate confirmed user-supplied destinations whose parent directory
    /// exists on disk, whose output is still missing, and for which the
    /// supported `deliver_file` route has not yet been attempted.
    static func untriedDeliveryRoutes(
        destinations: Set<URL>,
        attempted: Set<URL>,
        goal: String,
        readyArchiveCount: Int,
        readyCopyNames: Set<String>,
        inspectedByFolder: [URL: Set<URL>]
    ) -> [PendingDeliveryRoute] {
        var routes = [PendingDeliveryRoute]()
        for raw in destinations.sorted(by: { $0.path < $1.path }) {
            let output = raw.standardizedFileURL
            guard !attempted.contains(output),
                  namesDestination(output, in: goal),
                  !FileManager.default.fileExists(atPath: output.path) else { continue }
            let folder = output.deletingLastPathComponent()
            guard folder.resolvingSymlinksInPath().path == folder.path,
                  (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let isArchive = output.pathExtension.lowercased() == "zip"
            let hasReady: Bool
            let suggested: [URL]
            if isArchive {
                hasReady = readyArchiveCount == 1
                let sourceFolders = inspectedByFolder.filter { $0.key != folder && !$0.value.isEmpty }
                suggested = sourceFolders.count == 1
                    ? sourceFolders.values.first!.sorted { $0.path < $1.path }
                    : []
            } else {
                hasReady = readyCopyNames.contains(output.lastPathComponent)
                suggested = []
            }
            routes.append(PendingDeliveryRoute(
                destination: output,
                folder: folder,
                isArchive: isArchive,
                hasReadyArtifact: hasReady,
                suggestedInputs: suggested
            ))
        }
        return routes
    }

    /// Gate speculative mutating/navigation Finder UI commands at shared
    /// predispatch before posting events when a fully grounded, authorized
    /// `deliver_file` route already exists for that folder. Retains read-only
    /// actions, panel dismissal, and a first-time reconciled `Compress`.
    static func blocksSpeculativeFinderMutation(
        actionType: String,
        key: String? = nil,
        modifiers: [String]? = nil,
        menuPath: [String]? = nil,
        route: PendingDeliveryRoute
    ) -> Bool {
        guard route.hasReadyArtifact || !route.suggestedInputs.isEmpty else { return false }
        let mods = Set((modifiers ?? []).map { $0.lowercased() })
        switch actionType {
        case "type":
            return true
        case "key":
            guard let k = key?.lowercased() else { return false }
            if k == "escape" || k == "space" { return false }
            if k == "o", mods == ["command"] { return false }
            if k == "return", mods.isEmpty { return true }
            if k == "delete" || k == "backspace" { return true }
            if mods.contains("command") {
                if ["c", "v", "x", "d", "l", "n", "g"].contains(k) { return true }
            }
            return false
        case "menu":
            let leaf = (menuPath?.last ?? "")
                .trimmingCharacters(in: CharacterSet(charactersIn: ".… "))
                .lowercased()
            if leaf.hasPrefix("compress") {
                return route.hasReadyArtifact
            }
            return ["new folder", "duplicate", "make alias", "move to trash", "rename",
                    "go to folder", "paste", "move item here", "copy"].contains(leaf)
        default:
            return false
        }
    }
}
