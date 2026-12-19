import Foundation

/// One client create, then server-managed continuations on the same socket.
/// Tokens are local to one response. A queued update never authorizes input.
public struct GlideResponseSteering:Sendable {
    public enum Event:Sendable {
        case started(UUID), queued(UUID), retired(UUID), completed(UUID)
    }
    /// Provisional output stamped on the socket reader, before any asynchronous
    /// progress consumer can confuse a parent with its successor.
    public struct Fragment:Sendable {
        public let response:UUID
        /// Nil identifies the initial observation. Supply a new ID at steer.
        public let evidence:UUID?
        public let sequence:Int
        public let text:String
    }
    public typealias Output = @Sendable (Fragment) -> Void
    private(set) var evidence:UUID?
    private var sequence = 0

    mutating func fragment(_ text:String) -> Fragment? {
        guard let token, !pending, !ended, !text.isEmpty else {return nil}
        defer {sequence += 1}
        return Fragment(response:token,evidence:evidence,sequence:sequence,text:text)
    }

    public typealias Observer = @Sendable (Event) -> Void
    public enum Failure:String,Error {
        case stale, invalid, unsupported, rejected, requiresTool, missingResponse, overloaded
    }
    private let notify:Observer
    let inspecting:Bool
    private(set) var waitingForResults = false
    var needsReceiptConfirmation:Bool {inspecting && pending && !waitingForResults}
    private var id:String?
    private(set) var token:UUID?
    private var pending = false
    private var withheld:(id:String,name:String)?
    private var accepted:String?
    private var submitted:Data?
    private var ended = false
    private var seen = Set<String>()

    init(inspecting:Bool = false,_ notify:@escaping Observer) {
        self.inspecting = inspecting
        self.notify = notify
    }

    // An inspection can outlive the response that requested it. The server
    // must acknowledge the update and identify exactly our outstanding calls.
    mutating func confirmResults(_ event:[String:Any],calls:[GlideFunctionStream.Call]) throws {
        guard inspecting, pending, ended, !waitingForResults, let token, let accepted,
              let steer = event["steer"] as? [String:Any],
              steer["previous_response_id"] as? String == id, steer["id"] as? String == accepted,
              event["reason"] as? String == "waiting_for_required_input",
              let items = event["required_input"] as? [[String:Any]], !calls.isEmpty,
              items.count == calls.count else {throw Failure.invalid}
        var remaining = Dictionary(uniqueKeysWithValues:calls.map {($0.id,$0.name)})
        for item in items {
            guard item["type"] as? String == "function_call_output",
                  let key = item["call_id"] as? String,
                  let name = remaining.removeValue(forKey:key),
                  item["name"] as? String == name else {throw Failure.requiresTool}
        }
        waitingForResults = true
        notify(.retired(token))
    }

    mutating func finishInspections() throws {
        guard inspecting, ended, let token, !needsReceiptConfirmation else {throw Failure.invalid}
        if !waitingForResults {notify(.completed(token))}
        self.token = nil
    }

    mutating func submit(_ input:GlideVisionInput,on target:UUID,evidence:UUID? = nil) throws -> String {
        guard token == target, let id, (!ended || inspecting), !pending else {throw Failure.stale}
        let event:[String:Any] = ["type":"response.steer","previous_response_id":id,
            "input":[["role":"user","content":input.content]]]
        let data = try JSONSerialization.data(withJSONObject:event)
        if !inspecting {submitted = data}
        self.evidence = evidence
        pending = true
        return String(decoding:data,as:UTF8.self)
    }

    // A retired proposal was never returned to the host. Only acknowledge
    // that exact call if the provider requires its result before continuing.
    mutating func declineWithheld(_ event:[String:Any],tool:String,body:Data) throws -> String {
        guard !inspecting, pending, ended, let id, let accepted, submitted != nil,
              let withheld, withheld.name == tool,
              event["type"] as? String == "response.steer.pending",
              let steer = event["steer"] as? [String:Any],
              steer["previous_response_id"] as? String == id, steer["id"] as? String == accepted,
              event["reason"] as? String == "waiting_for_required_input",
              let items = event["required_input"] as? [[String:Any]], items.count == 1,
              items[0]["type"] as? String == "function_call_output",
              items[0]["name"] as? String == tool, items[0]["call_id"] as? String == withheld.id
        else {throw Failure.requiresTool}
        let reply = ["type":"function_call_output","call_id":withheld.id,
                     "output":"Superseded before execution. No input issued. Recompute with the updated observation."]
        self.withheld = nil
        self.submitted = nil
        return try GlideContinuousLoop.create(body,previous:id,input:JSONSerialization.data(withJSONObject:[reply]))
    }

    mutating func finishDecision() throws {
        guard !inspecting, !pending, !ended, let token else {throw Failure.stale}
        notify(.completed(token))
        self.token = nil
    }

    // Only this explicit failure tells us the queued update was not applied
    // and requests a client continuation. Never replay data echoed by the peer.
    mutating func explicitSuccessor(_ event:[String:Any],body:Data) throws -> String? {
        guard event["type"] as? String == "response.steer.failed",
              let steer = event["steer"] as? [String:Any],
              let error = (event["error"] ?? steer["error"]) as? [String:Any],
              error["code"] as? String == "successor_creation_failed" else {return nil}
        guard !inspecting, pending, ended, let id, let accepted, let submitted,
              steer["previous_response_id"] as? String == id,
              steer["id"] as? String == accepted,
              let original = try JSONSerialization.jsonObject(with:submitted) as? [String:Any],
              let input = original["input"] as? [[String:Any]] else {throw Failure.invalid}
        self.submitted = nil
        return try GlideContinuousLoop.create(body,previous:id,input:JSONSerialization.data(withJSONObject:input))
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
            sequence = 0
            submitted = nil
            withheld = nil
            pending = false
            accepted = nil
            ended = false
            notify(.started(next))
            return inspecting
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
            if inspecting {
                guard type == "response.completed" else {throw Failure.rejected}
                return true
            }
            if pending {
                let details = response?["incomplete_details"] as? [String:Any]
                guard type == "response.completed" || details?["reason"] as? String == "steered"
                else {throw Failure.rejected}
                if type == "response.completed", response?["status"] as? String == "completed",
                   let output = response?["output"] as? [[String:Any]] {
                    let calls = output.filter {$0["type"] as? String == "function_call"}
                    if calls.count == 1, let call = calls.first, call["status"] as? String == "completed",
                       let key = call["call_id"] as? String, !key.isEmpty, let name = call["name"] as? String {
                        withheld = (key,name)
                    }
                }
                notify(.retired(token))
                return false
            }
            if type == "response.completed", response?["status"] as? String == "completed" {
                notify(.completed(token))
            }
            return true
        case "error","response.failed","response.refusal.done": return true
        default: return (!pending || inspecting) && !ended && token != nil
        }
    }
}
