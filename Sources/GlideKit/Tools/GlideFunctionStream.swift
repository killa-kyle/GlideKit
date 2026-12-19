import Foundation

/// One Responses stream. Only use when the host accepts each completed
/// function call independently of the response's eventual outcome.
public struct GlideFunctionStream: Sendable {
    public struct Call: Sendable {
        public let id:String
        public let name:String
        public let arguments:Data
    }
    public enum Failure:Error {case invalidEvent, duplicate, unexpectedTool, closed}
    public private(set) var completed = false
    private var response:String?
    private var calls = Set<String>()
    private var items = Set<String>()
    private var lastIndex = -1
    private var closed = false
    private let allowed:Set<String>

    public init(allowing names:Set<String>) {allowed = names}

    /// Feed complete event bodies in wire order. Never replay the final
    /// response as a second set of commands. Validate arguments, scene and
    /// consent in the host before dispatch, even for a permitted tool name.
    public mutating func receive(_ data:Data) throws -> Call? {
        guard !closed else {throw Failure.closed}
        closed = true // A malformed stream cannot be resumed.
        guard data.count <= 2_097_152,
              let event = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let type = event["type"] as? String else {throw Failure.invalidEvent}
        if let id = event["response_id"] {
            guard let response, id as? String == response else {throw Failure.invalidEvent}
        }
        if type == "response.output_item.added" || type == "response.function_call_arguments.delta" {
            guard response != nil else {throw Failure.invalidEvent}
        }
        var call:Call?
        switch type {
        case "response.created":
            guard response == nil, let body = event["response"] as? [String:Any],
                  let id = body["id"] as? String, !id.isEmpty else {throw Failure.invalidEvent}
            response = id
        case "response.output_item.done":
            guard response != nil, let item = event["item"] as? [String:Any],
                  let kind = item["type"] as? String else {throw Failure.invalidEvent}
            if kind == "function_call" {
                guard item["status"] as? String == "completed",
                      let index = event["output_index"] as? Int, index > lastIndex,
                      let itemID = item["id"] as? String, !itemID.isEmpty,
                      let id = item["call_id"] as? String, !id.isEmpty,
                      let name = item["name"] as? String, !name.isEmpty,
                      let text = item["arguments"] as? String else {throw Failure.invalidEvent}
                guard allowed.contains(name) else {throw Failure.unexpectedTool}
                guard items.insert(itemID).inserted, calls.insert(id).inserted else {throw Failure.duplicate}
                let bytes = Data(text.utf8)
                guard try JSONSerialization.jsonObject(with:bytes) is [String:Any] else {throw Failure.invalidEvent}
                lastIndex = index
                call = Call(id:id,name:name,arguments:bytes)
            }
        case "response.completed":
            guard let response, let body = event["response"] as? [String:Any],
                  body["id"] as? String == response, body["status"] as? String == "completed"
            else {throw Failure.invalidEvent}
            completed = true
            return nil
        case "error","response.failed","response.incomplete","response.refusal.delta","response.refusal.done":
            throw Failure.closed
        default:break
        }
        closed = false
        return call
    }
}
