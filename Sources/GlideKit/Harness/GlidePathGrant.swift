import Foundation
import Darwin

/// Issued by the host, never decoded from a tool call. Recheck identity at use.
public struct GlidePathGrant: Sendable {
    public let allowedReadFiles: [URL: GlideFileDelivery.FileIdentity]
    public let allowedDestinations: Set<URL>
    public let protectedOriginals: Set<URL>
    public let baselineFolders: Set<URL>
    private let parents: [URL: GlideFileDelivery.FileIdentity]

    public init(read: Set<URL> = [], create: Set<URL> = [], folders: Set<URL> = []) {
        var files = [URL: GlideFileDelivery.FileIdentity]()
        for url in read where Self.safe(url) {
            if let id = Self.regularID(url) { files[url] = id }
        }
        allowedReadFiles = files
        protectedOriginals = Set(files.keys)
        baselineFolders = folders.filter { Self.safe($0) && Self.directoryID($0) != nil }
        var outputs = Set<URL>()
        var identities = [URL: GlideFileDelivery.FileIdentity]()
        for url in create where Self.safe(url) && !read.contains(url) {
            let parent = url.deletingLastPathComponent()
            guard let id = Self.directoryID(parent), Self.absent(url) else { continue }
            outputs.insert(url)
            identities[parent] = id
        }
        allowedDestinations = outputs
        parents = identities
    }

    private static func safe(_ url: URL) -> Bool {
        url.isFileURL && url.path == url.standardizedFileURL.path &&
        url.deletingLastPathComponent().path != "/" &&
        !url.pathComponents.contains(where: { $0.hasPrefix(".") }) &&
        url.resolvingSymlinksInPath().path == url.path
    }

    private static func regularID(_ url: URL) -> GlideFileDelivery.FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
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
        guard allowedDestinations.contains(url), let id = parents[folder], Self.safe(url) else { return false }
        return Self.directoryID(folder) == id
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
