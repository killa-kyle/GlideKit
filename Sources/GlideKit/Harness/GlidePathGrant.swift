import Foundation
import Darwin

/// Issued by the host, never decoded from a tool call. Recheck identity at use.
public struct GlidePathGrant: Sendable {
    public let allowedReadFiles: [URL: GlideFileDelivery.FileIdentity]
    public private(set) var allowedDestinations: Set<URL>
    public let protectedOriginals: Set<URL>
    public let baselineFolders: Set<URL>
    private var parents: [URL: GlideFileDelivery.FileIdentity]
    private var folderIdentities: [URL: GlideFileDelivery.FileIdentity]
    /// An output with an uncreated parent still counts as a separate request.
    public var hasSingleDestination: Bool { allowedDestinations.count == 1 && pendingOutputs.isEmpty }
    private var pendingOutputs: Set<URL>
    private var pendingRoots: [URL: URL]

    public init(read: Set<URL> = [], create: Set<URL> = [], folders: Set<URL> = []) {
        var files = [URL: GlideFileDelivery.FileIdentity]()
        for url in read where Self.safe(url) {
            if let id = Self.regularID(url) { files[url] = id }
        }
        allowedReadFiles = files
        protectedOriginals = Set(files.keys)
        let explicitFolders = folders.filter { Self.safe($0) && Self.directoryID($0) != nil }
        baselineFolders = explicitFolders
        var folderIDs = [URL: GlideFileDelivery.FileIdentity]()
        for folder in explicitFolders {
            if let id = Self.directoryID(folder) { folderIDs[folder] = id }
        }
        var outputs = Set<URL>()
        var identities = [URL: GlideFileDelivery.FileIdentity]()
        var pending = Set<URL>()
        var roots = [URL: URL]()
        for url in create where Self.safe(url) && !read.contains(url) && Self.absent(url) {
            let parent = url.deletingLastPathComponent()
            if let id = Self.directoryID(parent) {
                outputs.insert(url)
                identities[parent] = id
                folderIDs[parent] = id
            } else if let root = Self.nearestGrantedAncestor(of: parent, in: explicitFolders),
                      let rootID = Self.directoryID(root), folderIDs[root] == rootID {
                pending.insert(url)
                roots[url] = root
            }
        }
        allowedDestinations = outputs
        parents = identities
        folderIdentities = folderIDs
        pendingOutputs = pending
        pendingRoots = roots
    }

    private static func nearestGrantedAncestor(of folder: URL, in granted: Set<URL>) -> URL? {
        var candidate = folder
        while candidate.path != "/" {
            if granted.contains(candidate) { return candidate }
            let next = candidate.deletingLastPathComponent()
            if next.path == candidate.path { break }
            candidate = next
        }
        return nil
    }

    private static func safe(_ url: URL) -> Bool {
        url.isFileURL && url.path == url.standardizedFileURL.path &&
        url.deletingLastPathComponent().path != "/" &&
        !url.pathComponents.contains(where: { $0.hasPrefix(".") }) &&
        url.resolvingSymlinksInPath().path == url.path
    }

    public static func regularID(_ url: URL) -> GlideFileDelivery.FileIdentity? {
        var info = stat()
        guard Self.safe(url), lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        return .init(info)
    }

    /// Retain the original identities across steering. Never re-authorize a
    /// replacement by taking a new snapshot of an old path.
    public init(continuing prior: Self, adding update: Self) {
        allowedReadFiles = prior.allowedReadFiles.merging(update.allowedReadFiles) { original, _ in original }
        protectedOriginals = Set(allowedReadFiles.keys)
        baselineFolders = prior.baselineFolders.union(update.baselineFolders)
        allowedDestinations = prior.allowedDestinations.union(update.allowedDestinations)
            .subtracting(prior.protectedOriginals)
        parents = prior.parents.merging(update.parents) { original, _ in original }
        folderIdentities = prior.folderIdentities.merging(update.folderIdentities) { original, _ in original }
        let pending = prior.pendingOutputs.union(update.pendingOutputs).subtracting(allowedDestinations)
        pendingOutputs = pending
        pendingRoots = prior.pendingRoots.merging(update.pendingRoots) { original, _ in original }
            .filter { pending.contains($0.key) }
    }

    private static func absent(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    private static func directoryID(_ url: URL) -> GlideFileDelivery.FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return .init(info)
    }

    /// Resolve only named, identity-bound inputs. Never infer a grant from an
    /// observed path, a directory grant, or an allowed output destination.
    public func namedDocument(_ value: String) -> URL? {
        let path: String
        if value.hasPrefix("/") {
            path = value
        } else {
            guard let url = URL(string: value), url.isFileURL,
                  (url.host ?? "").isEmpty, url.user == nil, url.password == nil,
                  url.port == nil, url.query == nil, url.fragment == nil,
                  url.path.hasPrefix("/") else { return nil }
            path = url.path
        }
        guard let input = allowedReadFiles.keys.first(where: { $0.path == path }),
              allowsRead(input), !FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return input
    }

    public func allowsRead(_ url: URL) -> Bool {
        guard let id = allowedReadFiles[url], Self.safe(url) else { return false }
        return Self.regularID(url) == id
    }

    public func allowsHandoff(from folder: URL, to file: URL) -> Bool {
        file.deletingLastPathComponent().path == folder.path && allowsRead(file)
    }

    /// Existing output is permitted only for an idempotent receipt check.
    /// Actual delivery remains exclusive and verifies the created file identity.
    public func namesOutput(_ url: URL) -> Bool {
        let folder = url.deletingLastPathComponent()
        guard allowedDestinations.contains(url), let id = parents[folder] ?? folderIdentities[folder],
              Self.safe(url) else { return false }
        return Self.directoryID(folder) == id
    }

    /// Bind an explicitly requested output whose parent folders were created
    /// during the turn under a granted folder. Every intermediate directory is
    /// identity-checked; symlinks, replacements, and pre-existing outputs fail.
    @discardableResult
    public mutating func bindPendingOutput(_ search: URL) -> Bool {
        let output = search.standardizedFileURL
        guard pendingOutputs.contains(output), let root = pendingRoots[output],
              let rootID = folderIdentities[root], Self.directoryID(root) == rootID,
              Self.safe(output), Self.absent(output) else { return false }
        let parent = output.deletingLastPathComponent()
        var chain = [URL]()
        var cursor = parent
        while cursor != root {
            guard cursor.path.hasPrefix(root.path + "/"), Self.safe(cursor) else { return false }
            chain.append(cursor)
            let next = cursor.deletingLastPathComponent()
            if next.path == cursor.path { return false }
            cursor = next
        }
        for directory in chain.reversed() {
            guard let id = Self.directoryID(directory) else { return false }
            folderIdentities[directory] = id
        }
        guard let parentID = folderIdentities[parent], Self.directoryID(parent) == parentID,
              !protectedOriginals.contains(output), !allowedReadFiles.keys.contains(output) else { return false }
        allowedDestinations.insert(output)
        parents[parent] = parentID
        pendingOutputs.remove(output)
        pendingRoots.removeValue(forKey: output)
        return true
    }

    /// Bind a single, still-vacant archive output to the current inspection.
    /// A capability hint only. The host must check the requested membership,
    /// authorization and all file identities again at dispatch.
    public func archiveOption(afterInspecting files: [URL]) -> URL? {
        guard !files.isEmpty, Set(files).count == files.count,
              Set(files.map { $0.deletingLastPathComponent() }).count == 1,
              files.allSatisfy(allowsRead) else { return nil }
        let outputs = allowedDestinations.filter { $0.pathExtension.lowercased() == "zip" }
        guard outputs.count == 1, let output = outputs.first,
              namesOutput(output), Self.absent(output) else { return nil }
        return output
    }

    /// True when an explicitly requested output is still awaiting folder creation.
    public func hasPendingOutput(_ search: URL) -> Bool {
        pendingOutputs.contains(search.standardizedFileURL)
    }
}

extension GlidePathGrant {
    /// Observation only. A different URL does not establish ownership or grant writes.
    public func copyStatus(original: URL, active: URL?, panel: String?, writableName: String?) -> String {
        var facts: [String] = []
        if let panel { facts.append("Focused panel \(panel).") }
        if let writableName {
            facts.append("Focused writable Name field \(String(reflecting: String(writableName.prefix(255)))).")
        }
        if let active {
            let identity: String
            if active == original {
                identity = "original"
            } else if let source = Self.regularID(original), let file = Self.regularID(active) {
                identity = source == file ? "same file as original" : "different file on disk"
                if source != file, namesOutput(active) {
                    facts.append("Active document is on disk at the requested destination. Content changes unverified.")
                }
            } else {
                identity = "different URL, file unconfirmed"
            }
            facts.append("Active document \(String(reflecting: active.lastPathComponent)) (\(identity)).")
        } else {
            facts.append("No active document URL. Save unconfirmed.")
        }
        for url in allowedDestinations.sorted(by: { $0.path < $1.path }).prefix(5) where namesOutput(url) {
            let state = FileManager.default.fileExists(atPath: url.path) ? "exists" : "not observed"
            facts.append("Destination \(String(reflecting: url.path)) \(state).")
        }
        return facts.joined(separator: " ")
    }
}

extension GlidePathGrant {
    /// Resolve only a host-observed, turn-created duplicate. Never discover
    /// a source by scanning the destination directory or matching a suffix.
    public func renamedDuplicate(to output: URL, copies: Set<URL>, original: URL,
                                 identity: GlideFileDelivery.FileIdentity,
                                 since start: Date) -> GlideFileDelivery? {
        guard namesOutput(output), copies.count == 1, let copy = copies.first,
              copy != original, copy != output, Self.safe(copy),
              !protectedOriginals.contains(copy), !allowedDestinations.contains(copy),
              copy.pathExtension.lowercased() == output.pathExtension.lowercased(),
              let sourceID = Self.regularID(original), sourceID != identity,
              let birth = try? copy.resourceValues(forKeys: [.creationDateKey]).creationDate, birth >= start,
              let transfer = try? GlideFileDelivery(createdFile: copy),
              transfer.fileIdentity == identity else { return nil }
        return transfer
    }
}

extension GlidePathGrant {
    /// Create an independent file from an already bound input. Both descriptor
    /// identities are checked before the exclusive, same-volume clone.
    public func duplicate(_ source: URL, to output: URL) throws -> GlideFileDelivery {
        guard allowsRead(source), let expected = allowedReadFiles[source],
              source.pathExtension.lowercased() == output.pathExtension.lowercased(),
              namesOutput(output), Self.absent(output) else {
            throw GlideFileDelivery.Failure.destinationUnavailable
        }
        let parent = output.deletingLastPathComponent()
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw GlideFileDelivery.Failure.invalidSource }
        defer { close(input) }
        let dir = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw GlideFileDelivery.Failure.destinationUnavailable }
        defer { close(dir) }
        var file = stat(), folder = stat()
        guard fstat(input, &file) == 0, fstat(dir, &folder) == 0,
              file.st_nlink == 1, file.st_size > 0, file.st_mode & S_IFMT == S_IFREG,
              GlideFileDelivery.FileIdentity(file) == expected,
              GlideFileDelivery.FileIdentity(folder) == parents[parent] else {
            throw GlideFileDelivery.Failure.changed
        }
        guard fclonefileat(input, dir, output.lastPathComponent, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var clone = stat()
        guard fstatat(dir, output.lastPathComponent, &clone, AT_SYMLINK_NOFOLLOW) == 0,
              clone.st_size == file.st_size, namesOutput(output), allowsRead(source),
              let receipt = try? GlideFileDelivery(createdFile: output),
              receipt.fileIdentity == GlideFileDelivery.FileIdentity(clone),
              receipt.fileIdentity != expected else { throw GlideFileDelivery.Failure.unverified }
        return receipt
    }
}
