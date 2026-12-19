import Foundation

/// One client create, then server-managed continuations on the same socket.
/// Tokens are local to one response. A queued update never authorizes input.
public struct GlideResponseSteering:Sendable {
    public enum Event:Sendable {
        case started(UUID), queued(UUID), retired(UUID), completed(UUID)
    }
    public typealias Observer = @Sendable (Event) -> Void
    public enum Failure:String,Error {
        case stale, invalid, unsupported, rejected, requiresTool, missingResponse, overloaded
    }
    private let notify:Observer
    private var id:String?
    private var token:UUID?
    private var pending = false
    private var accepted:String?
    private var ended = false
    private var seen = Set<String>()

    init(_ notify:@escaping Observer) {self.notify = notify}

    mutating func submit(_ input:GlideVisionInput,on target:UUID) throws -> String {
        guard token == target, let id, !ended, !pending else {throw Failure.stale}
        let event:[String:Any] = ["type":"response.steer","previous_response_id":id,
            "input":[["role":"user","content":input.content]]]
        let data = try JSONSerialization.data(withJSONObject:event)
        pending = true
        return String(decoding:data,as:UTF8.self)
    }

    /// Return true only for events belonging to a still-current response.
    mutating func admit(_ type:String,_ event:[String:Any]) throws -> Bool {
        let response = event["response"] as? [String:Any]
        let remote = response?["id"] as? String
        let steer = event["steer"] as? [String:Any]
        switch type {
        case "response.created":
            guard let remote, !remote.isEmpty, seen.insert(remote).inserted,
                  id == nil || (pending && ended && accepted != nil) else {throw Failure.invalid}
            let next = UUID()
            id = remote
            token = next
            pending = false
            accepted = nil
            ended = false
            notify(.started(next))
            return false
        case "response.steer.accepted":
            guard pending, let token, accepted == nil,
                  steer?["previous_response_id"] as? String == id,
                  let receipt = steer?["id"] as? String, !receipt.isEmpty else {throw Failure.invalid}
            accepted = receipt
            notify(.queued(token))
            return false
        case "response.steer.pending": throw Failure.requiresTool
        case "response.steer.failed":
            let detail = (event["error"] ?? steer?["error"]) as? [String:Any]
            switch detail?["code"] as? String {
            case "steering_not_supported": throw Failure.unsupported
            case "response_not_found": throw Failure.missingResponse
            case "too_many_pending_steers": throw Failure.overloaded
            case "invalid_input": throw Failure.invalid
            default: throw Failure.rejected
            }
        case "response.completed","response.incomplete":
            guard let token, remote == id, !ended else {throw Failure.invalid}
            ended = true
            if pending {
                let details = response?["incomplete_details"] as? [String:Any]
                guard type == "response.completed" || details?["reason"] as? String == "steered"
                else {throw Failure.rejected}
                notify(.retired(token))
                return false
            }
            if type == "response.completed", response?["status"] as? String == "completed" {
                notify(.completed(token))
            }
            return true
        case "error","response.failed","response.refusal.done": return true
        default: return !pending && !ended && token != nil
        }
    }
}
