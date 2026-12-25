#if SWIFT_PACKAGE
import GlideHarness
#endif
import Foundation

// Optional composer policy. Native delivery receives only approved identities.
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

    private static func absoluteParents(in goal: String) -> [URL] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w./-])(/[^\s"'“”‘’\x60,;!?()<>]+)/[A-Za-z0-9][A-Za-z0-9._-]*\.[A-Za-z0-9]+"#) else { return [] }
        return regex.matches(in: goal, range: NSRange(goal.startIndex..., in: goal)).flatMap { match -> [URL] in
            guard let range = Range(match.range(at: 1), in: goal) else { return [] }
            return explicitDirectories(in: String(goal[range]))
        }
    }

    /// Extract confirmed user-supplied output paths (existing real directory +
    /// explicitly paired filename) that do not yet exist on disk. Ignores
    /// explicitly negated destinations (e.g. "do not save X in /dir").
    /// Nearest existing safe ancestor folder for each absolute output path.
    /// This permits an explicitly named output whose intermediate folder will
    /// be created during the turn without granting unrelated writes.
    static func explicitOutputAncestors(in goal: String) -> [URL] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w./-])(?:/[^\s"'“”‘’\x60,;!?()<>]+)+\.[A-Za-z0-9]{1,10}"#) else {
            return []
        }
        var found = [URL]()
        var seen = Set<String>()
        for match in regex.matches(in: goal, range: NSRange(goal.startIndex..., in: goal)) {
            guard let range = Range(match.range, in: goal) else { continue }
            let candidate = String(goal[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;!)]"))
            let output = URL(fileURLWithPath: candidate, isDirectory: false).standardizedFileURL
            guard output.path == candidate, !output.pathComponents.contains(where: { $0.hasPrefix(".") }) else { continue }
            var parent = output.deletingLastPathComponent()
            while parent.path != "/" {
                if parent.resolvingSymlinksInPath().path == parent.path,
                   (try? parent.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    if seen.insert(parent.path).inserted { found.append(parent) }
                    break
                }
                let next = parent.deletingLastPathComponent()
                if next.path == parent.path { break }
                parent = next
            }
        }
        return found
    }

    static func explicitMissingDestinations(in goal: String) -> Set<URL> {
        let dirs = Set(explicitDirectories(in: goal) + absoluteParents(in: goal))
        let nestedRoots = Set(explicitOutputAncestors(in: goal))
        guard !dirs.isEmpty || !nestedRoots.isEmpty else { return [] }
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
        // Absolute output paths whose parent or ancestor folders do not exist yet.
        if let regex = try? NSRegularExpression(pattern: #"(?<![\w./-])(?:/[^\s"'“”‘’\x60,;!?()<>]+)+\.[A-Za-z0-9]{1,10}"#),
           let rootList = nestedRoots as Set<URL>? {
            for match in regex.matches(in: goal, range: NSRange(goal.startIndex..., in: goal)) {
                guard let fullRange = Range(match.range, in: goal) else { continue }
                let candidate = String(goal[fullRange]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;!)]"))
                let output = URL(fileURLWithPath: candidate, isDirectory: false).standardizedFileURL
                guard output.path == candidate, !output.pathComponents.contains(where: { $0.hasPrefix(".") }),
                      namesDestination(output, in: goal), !FileManager.default.fileExists(atPath: output.path) else { continue }
                let prefixStart = goal.index(fullRange.lowerBound, offsetBy: -48, limitedBy: goal.startIndex) ?? goal.startIndex
                let preceding = String(goal[prefixStart..<fullRange.lowerBound])
                if let negation,
                   negation.firstMatch(in: preceding, range: NSRange(preceding.startIndex..., in: preceding)) != nil { continue }
                var parent = output.deletingLastPathComponent()
                var reachesRoot = false
                while parent.path != "/" {
                    if rootList.contains(parent) { reachesRoot = true; break }
                    let next = parent.deletingLastPathComponent()
                    if next.path == parent.path { break }
                    parent = next
                }
                if reachesRoot { found.insert(output) }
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

public extension GlidePathGrant {
    /// Derive the scope once from trusted input before any tool runs.
    static func composerRequest(_ request: String) -> Self {
        let folders = Set(GlideFileDelivery.explicitDirectories(in: request)
            + GlideFileDelivery.explicitOutputAncestors(in: request))
        var sources = Set(GlideFileDelivery.explicitExistingFiles(in: request))
        for folder in folders {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names where !name.hasPrefix(".") && !name.contains("\n") && request.contains(name) {
                let pattern = #"(?<![\w./-])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\w/-]|\.[\w])"#
                if request.range(of: pattern, options: .regularExpression) != nil {
                    sources.insert(folder.appendingPathComponent(name, isDirectory: false))
                }
            }
        }
        return Self(read: sources, create: GlideFileDelivery.explicitMissingDestinations(in: request), folders: folders)
    }
}

public extension GlidePathGrant {
    /// An already-open file can be a destination in its own right.
    /// This is contextual evidence only. It never grants a read or a write.
    func existingEditTarget(_ document: URL, request: String) -> Bool {
        guard document.isFileURL, !allowedDestinations.isEmpty,
              !namesOutput(document), !hasPendingOutput(document) else { return false }
        let name = NSRegularExpression.escapedPattern(for: document.lastPathComponent)
        let path = NSRegularExpression.escapedPattern(for: document.path)
        let ambiguous = allowedReadFiles.keys.contains { $0 != document && $0.lastPathComponent == document.lastPathComponent }
        let source = ambiguous ? path : "(?:" + path + "|" + name + ")"
        let quoted = #"[“”"'‘’`]?"# + source + #"(?![\w/-]|\.[\w])"#
        // A separate copy can have a later name or additional operations
        // between source and destination. Never infer an in-place constraint
        // just because the new name is in another clause.
        let branch = #"(?i:\b(?:duplicate|copy|export)\s+(?:the\s+file\s+)?)"# + quoted
        if request.range(of: branch, options: .regularExpression) != nil { return false }
        let direct = #"(?i:\b(?:edit|update|revise|reformat|overwrite)\s+)"#
        let into = #"(?i:\b(?:write|save|record|append|put|enter|add)\b[^.!?;\n]{0,360}?\s(?:in|into|to)\s+)"#
        return request.range(of: "(?:" + direct + "|" + into + ")" + quoted,
                             options: .regularExpression) != nil
    }

    /// A folder paired with another output is not a blanket destination
    /// for a named document edited in place. Never infer a new grant here.
    func separateOutputs(for document: URL, request: String, folder: URL? = nil,
                         edited: Bool = false) -> [String] {
        guard document.isFileURL, !allowedDestinations.isEmpty,
              edited || !allowsRead(document),
              !namesOutput(document), !hasPendingOutput(document) else { return [] }
        let name = NSRegularExpression.escapedPattern(for: document.lastPathComponent)
        let named = #"(?<![\w./-])"# + name + #"(?![\w/-]|\.[\w])"#
        let fullPath = NSRegularExpression.escapedPattern(for: document.path)
        let exact = #"(?<![\w./-])"# + fullPath + #"(?![\w/-]|\.[\w])"#
        let explicitlyNamed = request.range(of: exact, options: .regularExpression) != nil
        guard explicitlyNamed || request.range(of: named, options: .regularExpression) != nil else { return [] }

        let outputs = allowedDestinations.filter {
            $0 != document &&
            (folder == nil || folder?.standardizedFileURL.path == $0.deletingLastPathComponent().path) &&
            namesOutput($0)
        }
        // A copy instruction must connect the source and the authorized output
        // in the same clause. A matching filename elsewhere is insufficient.
        let clauses = request.replacingOccurrences(of: #"[.!?]\s+|[;\n]"#, with: "\n", options: .regularExpression)
            .components(separatedBy: "\n")
        let ambiguousSource = allowedReadFiles.keys.contains { $0 != document && $0.lastPathComponent == document.lastPathComponent }
        let intendedCopy = outputs.contains { output in
            clauses.contains { clause in
                guard clause.range(of: #"(?i)\b(?:do not|don[’']t|never|without)\b"#, options: .regularExpression) == nil,
                      GlideFileDelivery.namesDestination(output, in: clause) else { return false }
                let verb = #"(?i:\b(?:copy|duplicate|save)\s+(?:the\s+file\s+)?)[“”"'‘’]?"#
                let source = explicitlyNamed || ambiguousSource ? exact : "(?:" + exact + "|" + named + ")"
                let relation = #"[“”"'‘’]?\s+(?i:to|as|in|into|under|at)\s+"#
                return clause.range(of: verb + source + relation, options: .regularExpression) != nil
            }
        }
        if intendedCopy { return [] }
        let separate = outputs.filter { $0.deletingLastPathComponent() != document.deletingLastPathComponent() }
        let byName = Dictionary(grouping: separate, by: \.lastPathComponent)
        return separate.map { byName[$0.lastPathComponent]?.count == 1 ? $0.lastPathComponent : $0.path }.sorted()
    }

    /// Scope metadata only. The host rechecks permissions and identity at use.
    func capabilitySummary(delivered: Set<URL> = []) -> String {
        let inputs = allowedReadFiles.keys.map(\.path).sorted()
        let outputs = allowedDestinations.subtracting(delivered).map(\.path).sorted()
        let completed = allowedDestinations.intersection(delivered).map(\.path).sorted()
        var lines = [String]()
        for (label, paths) in [("Named inputs (inspect_files for plain text)", inputs),
                               ("Output paths (deliver_file)", outputs),
                               ("Previously delivered", completed)] where !paths.isEmpty {
            lines.append(label + " " + String(reflecting: Array(paths.prefix(20))))
        }
        return lines.joined(separator: "\n")
    }
}

public extension GlidePathGrant {
    /// A named foreground document may be outside the destination directory.
    /// This ticket cannot be used to inspect files or authorize other paths.
    struct ObservedCopy: Sendable {
        private let source: URL
        private let grant: GlidePathGrant

        fileprivate init?(grant: GlidePathGrant, source: URL, request: String, documents: Set<URL>) {
            let name = source.lastPathComponent
            let token = #"(?<![\w./-])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\w/-]|\.[\w])"#
            guard !source.pathExtension.isEmpty, !name.contains(where: \.isNewline),
                  request.range(of: token, options: .regularExpression) != nil,
                  !grant.allowedReadFiles.keys.contains(where: { $0.lastPathComponent == name }),
                  !grant.allowedDestinations.contains(source),
                  grant.allowedDestinations.contains(where: { $0.pathExtension.lowercased() == source.pathExtension.lowercased() }),
                  documents.filter({ $0.lastPathComponent == name }) == [source] else { return nil }
            self.source = source
            self.grant = GlidePathGrant(continuing: grant, adding: GlidePathGrant(read: [source]))
            guard self.grant.allowsRead(source) else { return nil }
        }

        public func matches(_ live: URL, documents: Set<URL>) -> Bool {
            live == source && documents.filter { $0.lastPathComponent == source.lastPathComponent } == [source]
                && grant.allowsRead(source)
        }

        public func duplicate(_ live: URL, documents: Set<URL>, to output: URL) throws -> GlideFileDelivery {
            guard matches(live, documents: documents), grant.namesOutput(output),
                  output.pathExtension.lowercased() == source.pathExtension.lowercased()
            else { throw GlideFileDelivery.Failure.invalidSource }
            return try grant.duplicate(source, to: output)
        }
    }

    func observedCopy(_ live: URL, request: String, documents: Set<URL>) -> ObservedCopy? {
        ObservedCopy(grant: self, source: live, request: request, documents: documents)
    }
}
