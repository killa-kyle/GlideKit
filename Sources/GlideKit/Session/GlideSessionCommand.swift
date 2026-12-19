import Foundation

/// Lifecycle messages belong to the host, outside the desktop input batch.
/// Decoding never grants authority to click, type, or approve a proposal.
public enum GlideSessionCommand:GlideIdentifiedCommand, Sendable, Equatable {
    case hangup
    case canvas(String, drawing:String?)
    case listCanvases
    case confirm(milliseconds:Int, point:CGPoint)
    case cancelConfirmation
    case activate(Int), dismiss(Int), finish(Int)

    public enum Failure:Error {case malformed, unsupported}
    public var commandKind:GlideCommandKind? {
        switch self {
        case .hangup: return .hangup
        case .canvas: return .canvas
        case .listCanvases: return .canvasList
        case .confirm: return .confirm
        case .cancelConfirmation: return .cancelConfirmation
        case .activate: return .activate
        case .dismiss: return .dismiss
        case .finish: return .finish
        }
    }

    /// Strict single-record adapter for explicit host input. The canvas body
    /// is opaque here. The drawing host must parse it as a mark, never input.
    public init(record:String) throws {
        guard !record.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)
        else {throw Failure.malformed}
        let parts = record.split(separator:" ",maxSplits:2).map(String.init)
        guard let name = parts.first,let kind = GlideCommandKind(rawValue:name) else {throw Failure.unsupported}
        switch kind {
        case .hangup,.canvasList,.cancelConfirmation:
            guard parts.count == 1 else {throw Failure.malformed}
            self = kind == .hangup ? .hangup : kind == .canvasList ? .listCanvases : .cancelConfirmation
        case .activate,.dismiss,.finish:
            guard parts.count == 2,let id = Int(parts[1]), id > 0 else {throw Failure.malformed}
            self = kind == .activate ? .activate(id) : kind == .dismiss ? .dismiss(id) : .finish(id)
        case .canvas:
            guard parts.count >= 2, !parts[1].isEmpty else {throw Failure.malformed}
            self = .canvas(parts[1],drawing:parts.count == 3 ? parts[2] : nil)
        case .confirm:
            guard parts.count == 3,let ms = Int(parts[1]),ms > 0 else {throw Failure.malformed}
            let xy = parts[2].split(separator:",",omittingEmptySubsequences:false)
            guard xy.count == 2,let x = Double(xy[0]),let y = Double(xy[1]),
                  x.isFinite,y.isFinite,x >= 0,y >= 0 else {throw Failure.malformed}
            self = .confirm(milliseconds:ms,point:CGPoint(x:x,y:y))
        default: throw Failure.unsupported
        }
    }
}

/// One review owner per session. Submitting a new review retires the old
/// one. A late dismissal or timeout cannot resolve a newer request.
@MainActor public final class GlidePendingReview {
    public enum Outcome:Sendable {case acknowledged,cancelled,expired,replaced}
    public private(set) var id:UUID?
    private var callback:((Outcome)->Void)?
    private var timer:Task<Void,Never>?
    public init() {}
    deinit {timer?.cancel()}

    @discardableResult public func begin(milliseconds:Int, completed:@escaping (Outcome)->Void) throws -> UUID {
        guard milliseconds > 0 else {throw GlideSessionCommand.Failure.malformed}
        let old = callback
        timer?.cancel()
        let key = UUID()
        id = key
        callback = completed
        timer = Task { [weak self] in
            do {try await Task.sleep(for:.milliseconds(milliseconds))}
            catch {return}
            self?.resolve(key,.expired)
        }
        old?(.replaced)
        return key
    }

    public func resolve(_ key:UUID,_ outcome:Outcome) {
        guard id == key else {return}
        let notify = callback
        timer?.cancel()
        timer = nil
        callback = nil
        id = nil
        notify?(outcome)
    }
}
