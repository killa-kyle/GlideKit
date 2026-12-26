import Foundation

extension MacAgentHost {
    /// Validate the whole request before approval, activation or any input.
    /// Dynamic checks (focus, permissions, sheet and document) still run per step.
    static func validateBatch(_ actions: [UIAction]) throws {
        for (index, action) in actions.enumerated() {
            func reject(_ reason: String) -> Problem {
                Problem("Action \(index + 1): \(reason) No actions in this batch were sent.")
            }
            if action.controlReference != nil {
                guard action.type == "click_label", actions.count == 1,
                      (action.clicks ?? 1) == 1, (action.button ?? "left") == "left",
                      (action.modifiers ?? []).isEmpty else {
                    throw reject("Use a control reference with one unmodified label click only.")
                }
            }
            switch action.type {
            case "click", "move":
                guard action.x != nil, action.y != nil, action.label == nil else {
                    throw reject("Use x and y without a label.")
                }
            case "click_label":
                guard action.x == nil, action.y == nil,
                      action.label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                    throw reject("Use a visible label without coordinates.")
                }
            case "menu":
                guard let path = action.path, path.count >= 2,
                      path.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    throw reject("Provide a complete menu path from the menu title to the command.")
                }
            case "key", "hold":
                guard let key = action.key, !key.isEmpty else { throw reject("Missing key.") }
                let hold = action.type == "hold"
                if hold && NativeModifier.named(key.lowercased()) != nil { continue }
                let chord = hold ? key : ((action.modifiers ?? []) + [key]).joined(separator: "+")
                guard KeyStroke(chord) != nil else {
                    throw reject("Use a base key with optional modifiers. Use hold for a modifier alone.")
                }
            case "type":
                guard let text = action.text, !text.isEmpty, text.utf8.count <= 16_384 else {
                    throw reject("Provide nonempty text up to 16 KB.")
                }
            case "drag":
                guard action.from_x != nil, action.from_y != nil, action.to_x != nil, action.to_y != nil else {
                    throw reject("Provide both drag endpoints.")
                }
            case "scroll":
                guard (action.x == nil) == (action.y == nil),
                      [action.dx, action.dy, action.delta_x, action.delta_y, action.amount]
                        .compactMap({ $0 }).allSatisfy({ abs($0) <= Double(Int32.max) }),
                      action.resolvedDX != 0 || action.resolvedDY != 0 else {
                    throw reject("Use a nonzero scroll delta. Supply both coordinates or neither.")
                }
            case "release", "wait", "angle": break
            default: throw reject("Unknown action.")
            }
        }
    }
}

extension MacAgentHost.UIAction {
    /// A commit or dismissal changes the owner of subsequent input.
    var endsNameEditing: Bool {
        guard type == "key", let key, (modifiers ?? []).isEmpty,
              let stroke = KeyStroke(key), stroke.flags.isEmpty else { return false }
        return stroke.code == 36 || stroke.code == 53
    }

    var validInNameEditor: Bool {
        if type == "type" || type == "wait" || endsNameEditing { return true }
        guard type == "key", let key,
              let stroke = KeyStroke(((modifiers ?? []) + [key]).joined(separator: "+")) else { return false }
        return stroke.code == 0 && stroke.flags == .maskCommand
    }
}

/// Early readback is permitted only for a stable burst of changes after dispatch.
/// Silence, continuous churn, edits and document transitions keep the full delay.
struct ObservationSettle {
    private var revision: UInt64
    private var changedAt: Duration?

    init(revision: UInt64) { self.revision = revision }

    mutating func ready(revision: UInt64, elapsed: Duration) -> Bool {
        if self.revision != revision {
            self.revision = revision
            changedAt = elapsed
        }
        guard let changedAt else { return false }
        return elapsed >= .milliseconds(100) && elapsed - changedAt >= .milliseconds(70)
    }
}

/// Plan only which optional probes have a consumer. Never cache a live
/// field, row, permission or keyboard layout across a suspension.
struct BatchObservationPlan {
    private(set) var laterClicks: [Int] = []
    private(set) var editorBeforeClick: Set<Int> = []
    private var previousInput: [Int: Int] = [:]
    private let multipleEntriesWithKeys: Bool
    let canSettleEarly: Bool

    init(_ actions: [MacAgentHost.UIAction]) {
        var previous: Int?
        var entries = 0
        var hasKey = false
        var hasScroll = false
        var movementOnly = true
        for (index, action) in actions.enumerated() {
            if action.type != "scroll" && action.type != "move" { movementOnly = false }
            switch action.type {
            case "wait": continue
            case "scroll": hasScroll = true
            case "key": hasKey = true
            case "click" where index > 0: laterClicks.append(index)
            case "type":
                entries += 1
                if let previous {
                    previousInput[index] = previous
                    if ["click", "click_label"].contains(actions[previous].type) {
                        editorBeforeClick.insert(previous)
                    }
                }
            default: break
            }
            previous = index
        }
        multipleEntriesWithKeys = hasKey && entries > 1
        canSettleEarly = movementOnly && hasScroll
    }

    func checkEditor(at index: Int, in actions: [MacAgentHost.UIAction]) -> Bool {
        guard index > 0, actions[index].type == "type" else { return false }
        return multipleEntriesWithKeys || previousInput[index].map { actions[$0].needsFreshEditor } == true
    }
}
