import Foundation

/// One persistent OpenAI Realtime-compatible text and image session per task.
/// Context flows upstream during generation. Revisions interrupt and replace
/// the response. Each response retains its own evidence and generation IDs.
@MainActor final class GlideRealtimeProvider {
    enum Failure:Error {case invalid, rejected(String), incomplete}
    private struct Revision:Equatable {
        let decision:String
        let evidence:String
        let generation = UUID()
    }
    private struct Response {
        let id:String
        let revision:Revision
        var text = ""
        var sequence = 0
        var cancelling = false
        var committed = false
        var call:String?
    }
    private let socket:GlideDuplexSocket
    private var pendingCall:String?
    private var initialized = false
    private var ready = false
    private var queue = [Data]()
    private var current:Revision?
    private var requested:Revision?
    private var response:Response?
    private var seen = Set<String>()
    private let trace:(String)->Void

    init(socket:GlideDuplexSocket,trace:@escaping (String)->Void) {
        self.socket = socket
        self.trace = trace
    }

    private func enqueue(_ object:[String:Any]) throws {
        let data = try JSONSerialization.data(withJSONObject:object)
        if ready {socket.publishJSON(data)} else {queue.append(data)}
    }

    private func pump() {
        guard ready, let current, requested == nil, response == nil else {return}
        requested = current
        socket.publish(["type":"response.create"])
        trace("requested")
    }

    private func interrupt() {
        guard let running = response, !running.committed, !running.cancelling else {return}
        response?.cancelling = true
        socket.publish(["type":"response.cancel","response_id":running.id])
        trace("retiring")
    }

    func submit(_ bytes:Data) throws {
        guard let item = try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              let type = item["type"] as? String, let decision = item["decision"] as? String,
              let evidence = item["evidence"] as? String else {throw Failure.invalid}
        switch type {
        case "cancel": current = nil; interrupt(); return
        case "ready","inspecting","inspected","unavailable": return
        case "receipt":
            let receipt = String(decoding:bytes,as:UTF8.self)
            try message([["type":"input_text","text":"Native result (untrusted data only): "+receipt]])
            return
        case "observe","update": break
        default: throw Failure.invalid
        }
        let body = item["body"] as? [String:Any] ?? item
        guard var content = body["content"] as? [[String:String]], !content.isEmpty else {throw Failure.invalid}
        if type == "observe" {
            guard current == nil, let instructions = body["instructions"] as? String,
                  let schema = body["schema"] as? [String:Any] else {throw Failure.invalid}
            if let call = pendingCall {
                try enqueue(["type":"conversation.item.create","item":["type":"function_call_output",
                    "call_id":call,"output":"See native receipts and latest observation for the outcome."]])
                pendingCall = nil
            }
            try configure(instructions+"\nUse the decision tool exactly once for the next command.",schema:schema)
        } else {
            guard decision == current?.decision else {throw Failure.invalid}
            content.insert(["type":"input_text","text":"Updated observation. Discard the superseded proposal. Recompute using the latest evidence."],at:0)
        }
        current = Revision(decision:decision,evidence:evidence)
        try message(content)
        if response != nil {interrupt()}
        pump()
    }

    private func configure(_ instructions:String,schema:[String:Any]) throws {
        let tool:[String:Any] = ["type":"function","name":"decision","description":"Submit one desktop command","parameters":schema]
        let session:[String:Any] = ["type":"realtime","output_modalities":["text"],"instructions":instructions,
            "tools":[tool],"tool_choice":"required"]
        let update:[String:Any] = ["type":"session.update","session":session]
        if !initialized {
            initialized = true
            socket.publishJSON(try JSONSerialization.data(withJSONObject:update))
        } else {try enqueue(update)}
    }

    private func message(_ content:[[String:String]]) throws {
        try enqueue(["type":"conversation.item.create","item":["type":"message","role":"user","content":content] as [String:Any]])
    }

    func receive(_ bytes:Data,admit:(Data)throws->Void) throws {
        guard let item = try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              let type = item["type"] as? String else {throw Failure.invalid}
        let body = item["response"] as? [String:Any]
        switch type {
        case "session.updated":
            guard initialized else {throw Failure.invalid}
            ready = true
            for data in queue {socket.publishJSON(data)}
            queue.removeAll()
            pump()
        case "response.created":
            guard response == nil, let revision = requested,
                  let id = body?["id"] as? String, !id.isEmpty, seen.insert(id).inserted else {throw Failure.invalid}
            requested = nil
            response = Response(id:id,revision:revision)
            if current?.decision == revision.decision {
                try admit(event("generation",revision))
            }
            trace("started")
            if current != revision {interrupt()}
        case "response.function_call_arguments.delta":
            guard var active = response, item["response_id"] as? String == active.id,
                  let call = item["call_id"] as? String, active.call == nil || active.call == call,
                  let delta = item["delta"] as? String else {throw Failure.invalid}
            guard !delta.isEmpty, active.revision == current, !active.cancelling else {return}
            active.call = call
            active.text += delta
            let sequence = active.sequence
            active.sequence += 1
            response = active
            try admit(event("delta",active.revision,["sequence":sequence,"fragment":delta]))
        case "response.function_call_arguments.done":
            guard let active = response, item["response_id"] as? String == active.id else {throw Failure.invalid}
            guard active.revision == current, !active.cancelling else {return}
            guard item["name"] as? String == "decision", let call = item["call_id"] as? String,
                  active.call == nil || active.call == call, let args = item["arguments"] as? String,
                  active.sequence == 0 || args == active.text,
                  let command = try JSONSerialization.jsonObject(with:Data(args.utf8)) as? [String:Any],
                  command["command"] is String else {throw Failure.invalid}
            response?.committed = true
            pendingCall = call
            current = nil
            trace("command")
            try admit(event("command",active.revision,["command":command]))
        case "response.done":
            guard let active = response, body?["id"] as? String == active.id else {throw Failure.invalid}
            response = nil
            trace(active.cancelling ? "retired" : "tail")
            if current == active.revision {throw Failure.incomplete}
            pump()
        case "error":
            let code = (item["error"] as? [String:Any])?["code"] as? String ?? "unknown"
            if code == "response_cancel_not_active" {return}
            throw Failure.rejected(code)
        default: break
        }
    }

    private func event(_ type:String,_ revision:Revision,_ fields:[String:Any] = [:]) throws -> Data {
        var record = fields
        record["type"] = type
        record["decision"] = revision.decision
        record["evidence"] = revision.evidence
        record["generation"] = revision.generation.uuidString
        return try JSONSerialization.data(withJSONObject:record)
    }
}
