import Foundation

/// Opt-in protocol for models whose text deltas arrive earlier than native
/// tool calls. Each newline is a commit. Never use for dependent actions.
public struct GlideCommandLines:Sendable {
    public static let instructions = """
    Use only newline-delimited JSON. Each line is an independent tool call
    committed immediately. Start sequence at 1 and increment by one.
    Each line must be one compact JSON object with exactly three keys:
    {"sequence":1,"name":"tool_name","arguments":{}}
    Replace the example name and arguments with the requested operation.
    Escape newlines inside strings. No markdown, commentary or final summary.
    """
    private let allowed:Set<String>
    private var responseID:String?
    private var itemID:String?
    private var commentary = Set<String>()
    private var text = Data()
    private var offset = 0
    private var count = 0
    private var sealed = false
    public private(set) var completed = false
    public private(set) var usage:GlideResponseUsage?
    public init(allowing:Set<String>) {allowed = allowing}

    public mutating func receive(_ bytes:Data) throws -> [GlideFunctionStream.Call] {
        typealias Object = [String:Any]
        let invalid = GlideFunctionStream.Failure.invalidEvent
        guard !sealed else {throw GlideFunctionStream.Failure.closed}
        sealed = true
        guard bytes.count <= 2_097_152,
              let event = try JSONSerialization.jsonObject(with:bytes) as? Object,
              let type = event["type"] as? String else {throw invalid}
        if let id = event["response_id"] {guard let responseID, id as? String == responseID else {throw invalid}}
        var result = [GlideFunctionStream.Call]()
        switch type {
        case "response.created":
            guard responseID == nil, let body = event["response"] as? Object,
                  let id = body["id"] as? String, !id.isEmpty else {throw invalid}
            responseID = id
        case "response.output_item.added":
            guard responseID != nil, let item = event["item"] as? Object else {throw invalid}
            if item["type"] as? String == "reasoning" {break}
            if item["phase"] as? String == "commentary" {
                guard itemID == nil, let id = item["id"] as? String, !id.isEmpty,
                      commentary.insert(id).inserted else {throw invalid}
                break
            }
            guard itemID == nil, Self.assistant(item),
                  commentary.isEmpty || item["phase"] as? String == "final_answer",
                  let id = item["id"] as? String, !id.isEmpty else {throw invalid}
            guard !commentary.contains(id) else {throw invalid}
            itemID = id
        case "response.output_text.delta":
            if let id = event["item_id"] as? String, commentary.contains(id) {break}
            guard let itemID, event["item_id"] as? String == itemID,
                  event["content_index"] as? Int == 0, let delta = event["delta"] as? String,
                  text.count + delta.utf8.count <= 2_097_152 else {throw invalid}
            let start = text.count
            text.append(contentsOf:delta.utf8)
            for end in start..<text.count where text[end] == 10 {
                result.append(try parse(end))
                offset = end+1
            }
        case "response.completed":
            guard let responseID, let itemID, let body = event["response"] as? Object,
                  body["id"] as? String == responseID, body["status"] as? String == "completed",
                  let output = body["output"] as? [Object] else {throw invalid}
            let messages = output.filter {
                if $0["type"] as? String == "reasoning" {return false}
                if let id = $0["id"] as? String, commentary.contains(id),
                   $0["phase"] as? String == "commentary" {return false}
                return true
            }
            guard messages.count == 1, let item = messages.first, Self.assistant(item),
                  item["id"] as? String == itemID, item["status"] as? String == "completed",
                  let parts = item["content"] as? [Object], parts.count == 1,
                  parts[0]["type"] as? String == "output_text", let final = parts[0]["text"] as? String,
                  text.elementsEqual(final.utf8) else {throw invalid}
            if offset < text.count {result.append(try parse(text.count))}
            guard count > 0 else {throw invalid}
            usage = GlideResponseUsage(response:body)
            completed = true
            return result
        case "error","response.failed","response.incomplete","response.refusal.delta","response.refusal.done":
            throw GlideFunctionStream.Failure.closed
        default:break
        }
        sealed = false
        return result
    }

    private static func assistant(_ item:[String:Any])->Bool {
        item["type"] as? String == "message" && item["role"] as? String == "assistant" &&
        (item["phase"] == nil || item["phase"] is NSNull || item["phase"] as? String == "final_answer")
    }

    private mutating func parse(_ end:Int) throws -> GlideFunctionStream.Call {
        guard let obj = try JSONSerialization.jsonObject(with:text[offset..<end]) as? [String:Any],
              obj.count == 3, let index = obj["sequence"] as? NSNumber,
              CFGetTypeID(index) != CFBooleanGetTypeID(), index.stringValue == String(count+1),
              let name = obj["name"] as? String, allowed.contains(name),
              let args = obj["arguments"] as? [String:Any] else {throw GlideFunctionStream.Failure.invalidEvent}
        count += 1
        return .init(id:String(count),name:name,arguments:try JSONSerialization.data(withJSONObject:args))
    }
}
