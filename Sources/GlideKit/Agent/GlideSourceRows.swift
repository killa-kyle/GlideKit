import Foundation

/// Detect a narrow, positive contradiction between a copied date and an
/// identifier in the same source table. Do not infer facts from missing rows.
public struct GlideSourceRows {
    private let supplied: Set<String>
    private var tables: [[String: Set<String>]] = []

    public init(request: String) {
        supplied = Self.dates(request)
    }

    public mutating func observe(_ rows: [String]) {
        var table: [String: Set<String>] = [:]
        for row in rows {
            let ids = Self.identifiers(row)
            guard ids.count == 1, let id = ids.first else { continue }
            let dates = Self.dates(row)
            guard !dates.isEmpty else { continue }
            table[id, default: []].formUnion(dates)
        }
        if !table.isEmpty { tables.append(table) }
    }

    public func check(_ proposed: String) -> GlideEffectReceipt? {
        guard !tables.isEmpty, proposed.count <= 2000 else { return nil }
        let ids = Self.identifiers(proposed)
        guard ids.count == 1, let id = ids.first else { return nil }
        let dates = Self.dates(proposed)
        guard dates.count == 1, let date = dates.first, !supplied.contains(date) else { return nil }
        let matches = tables.compactMap { $0[id] }.reduce(into: Set<String>()) { $0.formUnion($1) }
        guard matches.count == 1, let actual = matches.first else { return nil }
        let target = "row:" + id
        if actual == date { return .verified(target: target) }
        guard
              tables.contains(where: { table in
                  table[id] != nil && table.contains { $0.key != id && $0.value.contains(date) }
              }) else { return nil }
        return .pending(target: target, reason: "The proposed date \(date) belongs to another row. The observed row for \(id) shows \(actual). Recheck the source before writing.")
    }

    private static let identifier = try! NSRegularExpression(
        pattern: #"(?i)\b(?:v?\d+(?:\.\d+){2,}|[a-z]{2,12}-\d{2,})\b"#)
    private static let date = try! NSRegularExpression(
        pattern: #"(?i)\b(?:(\d{4})-(\d{2})-(\d{2})|([a-z]{3,9})\.?\s+(\d{1,2}),?\s+(\d{4})|(\d{1,2})\s+([a-z]{3,9})\.?\s+(\d{4}))\b"#)
    private static let months = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"]

    private static func identifiers(_ text: String) -> Set<String> {
        Set(identifier.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
            let token = (text as NSString).substring(with: $0.range).lowercased()
            return token.hasPrefix("v") && !token.contains("-") ? String(token.dropFirst()) : token
        })
    }

    private static func dates(_ text: String) -> Set<String> {
        Set(date.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { hit in
            func part(_ i: Int) -> String {
                let range = hit.range(at: i)
                return range.location == NSNotFound ? "" : (text as NSString).substring(with: range)
            }
            if !part(1).isEmpty { return part(0) }
            let month = String((part(4) + part(8)).lowercased().prefix(3))
            guard let index = months.firstIndex(of: month), let day = Int(part(5) + part(7)), (1...31).contains(day) else { return nil }
            return String(format: "%@-%02d-%02d", part(6) + part(9), index + 1, day)
        })
    }
}
