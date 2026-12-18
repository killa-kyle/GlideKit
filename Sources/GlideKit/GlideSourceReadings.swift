import Foundation

/// A decision boundary for multi-source readers. Labels identify lines only
/// within a single observation. A changed source needs a new selection even
/// when the old row number or value still exists in the document.
public struct GlideSourceReadings:Sendable {
    public enum Failure:Error {case changedScope}
    public typealias Refresh = @MainActor @Sendable () async throws -> [String:String]
    public let facts:[String:String]
    public let sources:[String]

    public init(_ facts:[String:String]) {
        self.facts = facts
        sources = facts.keys.sorted()
    }

    public func entries(for name:String) -> [(id:String,text:String)] {
        guard let index = sources.firstIndex(of:name), let text = facts[name] else {return []}
        let lines = text.split(whereSeparator: \.isNewline)
            .map {$0.trimmingCharacters(in:.whitespaces)}
            .filter { line in
                line.count <= 160 && line != "[Partial view]" && line != "unavailable" &&
                    !line.hasSuffix(" [occupied]") && line.contains(where:{$0.isLetter || $0.isNumber})
            }
        let prefix = "S"+String(index+1)+"R"
        return lines.enumerated().map {row,line in (id:prefix+String(row+1),text:line)}
    }

    public struct Selection:Sendable {
        public let unchanged:[String:String]
        public let unresolved:[String:[String:String]]
    }

    /// Return verified labels and the current evidence for every source
    /// requiring inference. The host must pin app and document identity
    /// across refresh and check the final result before presentation.
    public func resolve(_ labels:[String:String],refresh:Refresh? = nil) async throws -> Selection {
        try Task.checkCancellation()
        let current = try await refresh?() ?? facts
        try Task.checkCancellation()
        guard current.keys == facts.keys, labels.keys == facts.keys else {throw Failure.changedScope}
        let latest = GlideSourceReadings(current)
        var selected = [String:String]()
        var unresolved = [String:[String:String]]()
        for source in sources {
            let lines = Dictionary(uniqueKeysWithValues:latest.entries(for:source))
            if current[source] == facts[source], let label = labels[source], let value = lines[label] {
                selected[source] = value
            } else {unresolved[source] = lines}
        }
        return Selection(unchanged:selected,unresolved:unresolved)
    }
}
