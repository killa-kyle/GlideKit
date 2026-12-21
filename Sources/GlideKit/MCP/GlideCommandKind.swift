/// Semantic identity only. Hosts opt in without sending command arguments
/// or treating an arbitrary provider string as an executable instruction.
public protocol GlideIdentifiedCommand {
    var commandKind:GlideCommandKind? {get}
}

public enum GlideCommandKind:String, CaseIterable, Codable, Sendable, GlideIdentifiedCommand {
    case move, click, drag, scroll, press, hold, hotkey, text, sleep, wait
    case stop, hangup, release, inspect
    case box, fill, rect, line, platter, circle, arc, polyline, label, canvas, ink, angle
    case confirm, cancelConfirmation = "confirm.cancel", canvasList = "canvas.list"
    case clearAnnotations = "annotations.clear"
    case activate = "task.activate", dismiss = "task.dismiss", finish = "task.finish"

    public var commandKind:GlideCommandKind? {self}

    /// Semantic families for host registration, independent of scheduling policy.
    public enum Family:Sendable {case pointer, keyboard, timing, release, inspection, annotation, confirmation, task, session}
    public var family:Family {
        switch self {
        case .move,.click,.drag,.scroll,.angle: return .pointer
        case .press,.hold,.hotkey,.text: return .keyboard
        case .sleep,.wait: return .timing
        case .release: return .release
        case .inspect: return .inspection
        case .box,.fill,.rect,.line,.platter,.circle,.arc,.polyline,.label,.canvas,.ink,.canvasList,.clearAnnotations: return .annotation
        case .confirm,.cancelConfirmation: return .confirmation
        case .activate,.dismiss,.finish: return .task
        case .stop,.hangup: return .session
        }
    }
}
