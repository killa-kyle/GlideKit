import Foundation
import Darwin

/// A same-volume handoff of a host-verified output. Only the host can establish
/// provenance. Never construct this ticket from a model-supplied source path.
public struct GlideFileDelivery: Sendable {
    public enum Failure: Error { case invalidSource, destinationUnavailable, changed, unverified }
    private struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }
    public let source: URL
    private let identity: Identity
    private let parent: Identity

    public init(createdFile: URL) throws {
        guard createdFile.isFileURL, createdFile.host?.isEmpty != false,
              createdFile.standardizedFileURL.path == createdFile.path else { throw Failure.invalidSource }
        let directory = try Self.directory(createdFile.deletingLastPathComponent())
        defer { close(directory.fd) }
        guard let file = Self.regular(directory.fd, createdFile.lastPathComponent) else { throw Failure.invalidSource }
        source = createdFile
        identity = file
        parent = directory.id
    }

    private static func directory(_ folder: URL) throws -> (fd: Int32, id: Identity) {
        guard folder.path != "/", folder.standardizedFileURL.path == folder.path,
              folder.resolvingSymlinksInPath().path == folder.path else { throw Failure.destinationUnavailable }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.destinationUnavailable }
        var info = stat()
        guard fstat(fd, &info) == 0 else { close(fd); throw Failure.changed }
        return (fd, Identity(info))
    }

    private static func regular(_ fd: Int32, _ name: String) -> Identity? {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size > 0 else { return nil }
        return Identity(info)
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
        if Self.regular(to.fd, new) != identity {
            guard Self.regular(from.fd, old) == identity else { throw Failure.changed }
            guard renameatx_np(from.fd, old, to.fd, new, UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.destinationUnavailable
            }
        }
        var info = stat()
        guard Self.regular(to.fd, new) == identity,
              source.path == target.path || (fstatat(from.fd, old, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT),
              try Self.confirm(target, identity) else { throw Failure.unverified }
    }

    private static func confirm(_ target: URL, _ identity: Identity) throws -> Bool {
        try GlideFileDelivery(createdFile: target).identity == identity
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
}
