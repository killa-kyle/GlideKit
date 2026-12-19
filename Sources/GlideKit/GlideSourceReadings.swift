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

    public enum ConclusionError:Error {case missing(String), unstable}

    /// For pure, read-only conclusions. The provider may be called again if
    /// evidence changes while it is working. Never perform input in either
    /// callback. The host still owns source identity and final admission.
    public func conclude<Value:Sendable>(
        labels:[String:String], refresh:Refresh?, retries:UInt = 1,
        select:(_ source:String,_ lines:[String:String]) async throws -> String?,
        summarize:([String:String]) async throws -> Value
    ) async throws -> Value {
        guard !facts.isEmpty, labels.keys == facts.keys else {throw Failure.changedScope}
        var remaining = retries
        func sample() async throws -> GlideSourceReadings {
            try Task.checkCancellation()
            let latest = try await refresh?() ?? facts
            try Task.checkCancellation()
            guard latest.keys == facts.keys else {throw Failure.changedScope}
            return GlideSourceReadings(latest)
        }
        var current = try await sample()
        let first = current.facts
        var selected = try await resolve(labels,refresh:{first}).unchanged
        while true {
            let snapshot = current
            var recovered = false
            for name in sources where selected[name] == nil {
                let rows = Dictionary(uniqueKeysWithValues:snapshot.entries(for:name))
                let choice = try await select(name,rows)
                try Task.checkCancellation()
                guard let choice, rows.values.contains(choice) else {throw ConclusionError.missing(name)}
                selected[name] = choice
                recovered = true
            }
            if recovered && refresh != nil {current = try await sample()}
            if current.facts == snapshot.facts {
                let result = try await summarize(selected)
                try Task.checkCancellation()
                guard refresh != nil else {return result}
                current = try await sample()
                if current.facts == snapshot.facts {return result}
            }
            guard remaining > 0 else {throw ConclusionError.unstable}
            remaining -= 1
            for name in sources where current.facts[name] != snapshot.facts[name] {
                selected[name] = nil
            }
        }
    }
}
