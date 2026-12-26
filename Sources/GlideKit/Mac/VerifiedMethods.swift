import Foundation

/// Session-only hints. Store a method, never the arguments, document path,
/// content, recipient, or an authorization to replay the operation.
struct VerifiedMethods {
    // Learn a sequence only when the inspected set and the independently
    // verified archive coincide. Keep no filenames, arguments or contents.
    private(set) var verifiedInspectionAndDelivery = false

    mutating func recordArchive(inspected: Set<URL>, requested: [URL], verified: Bool) {
        verifiedInspectionAndDelivery = verified && !requested.isEmpty &&
            requested.count == inspected.count && Set(requested) == inspected
    }

    enum Save: String { case shortcut = "Command+S", menu = "Save menu command" }
    private struct Scope: Equatable {
        let bundle: String
        let kind: String
    }
    private var entries: [(Scope, Save)] = []

    mutating func record(bundle: String?, kind: String, method: Save, verified: Bool) {
        guard let bundle, !bundle.isEmpty, !kind.isEmpty else { return }
        let scope = Scope(bundle: bundle, kind: kind.lowercased())
        entries.removeAll { $0.0 == scope }
        guard verified else { return }
        if entries.count == 8 { entries.removeFirst() }
        entries.append((scope, method))
    }

    func hint(bundle: String?, kind: String) -> String? {
        guard let bundle, let method = entries.first(where: {
            $0.0 == Scope(bundle: bundle, kind: kind.lowercased())
        })?.1 else { return nil }
        return "Previously verified in this session for this app and file type: \(method.rawValue) saved in place. Check current target and permission before reuse."
    }
}
