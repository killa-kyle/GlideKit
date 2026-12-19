import Foundation

/// Only a complete string in the top-level sources array can start
/// a local read. The final tool arguments must confirm the same order.
struct GlideReadSelection {
    enum Failure:Error {case invalid}
    let allowed:Set<String>
    private(set) var names = [String]()
    private var prefix = ""
    init(allowed:Set<String>) {self.allowed = allowed}

    mutating func append(_ fragment:String) throws -> [String] {
        let count = names.count
        for c in fragment {
            if c == "," || c == "]", let decoded = try? decode(prefix + "]}") {
                try accept(decoded)
            }
            prefix.append(c)
        }
        return Array(names.dropFirst(count))
    }

    mutating func finish(_ arguments:String) throws -> [String] {
        let count = names.count
        try accept(decode(arguments))
        return Array(names.dropFirst(count))
    }

    private func decode(_ json:String) throws -> [String] {
        let value = try JSONDecoder().decode([String:[String]].self,from:Data(json.utf8))
        guard value.count == 1, let sources = value["sources"] else {throw Failure.invalid}
        return sources
    }

    private mutating func accept(_ sources:[String]) throws {
        guard !sources.isEmpty, sources.starts(with:names), Set(sources).count == sources.count,
              allowed.isSuperset(of:sources) else {throw Failure.invalid}
        names = sources
    }
}
