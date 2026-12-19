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
    public enum Format:Sendable {case responses, chatCompletions, responseCommandArray}
    private let format:Format
    private let allowed:Set<String>
    private var responseID:String?
    private var itemID:String?
    private var commentary = Set<String>()
    private var text = Data()
    private var array = GlideCommandArray("command")
    private var offset = 0
    private var count = 0
    private var sealed = false
    public private(set) var completed = false
    public private(set) var usage:GlideResponseUsage?
    public init(allowing:Set<String>,format:Format = .responses) {
        allowed = allowing
        self.format = format
    }

    public mutating func receive(_ bytes:Data) throws -> [GlideFunctionStream.Call] {
        typealias Object = [String:Any]
        let invalid = GlideFunctionStream.Failure.invalidEvent
        guard !sealed else {throw GlideFunctionStream.Failure.closed}
        sealed = true
        guard bytes.count <= 2_097_152,
              let event = try JSONSerialization.jsonObject(with:bytes) as? Object else {throw invalid}
        if format == .chatCompletions {
            let calls = try chat(event)
            sealed = completed
            return calls
        }
        guard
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
            result = try append(delta)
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
            if format == .responseCommandArray {
                guard array.complete else {throw invalid}
            } else if offset < text.count {result.append(try parse(text.count))}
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

    private mutating func append(_ delta:String) throws -> [GlideFunctionStream.Call] {
        var result = [GlideFunctionStream.Call]()
        let start = text.count
        text.append(contentsOf:delta.utf8)
        if format == .responseCommandArray {
            for object in try array.objects(Data(delta.utf8)) {
                result.append(try command(object))
            }
            return result
        }
        for end in start..<text.count where text[end] == 10 {
            result.append(try parse(end))
            offset = end+1
        }
        return result
    }

    // Chat streams have no terminal replay. Bind all deltas to one assistant
    // choice and commit an unterminated last line only on a clean stop.
    private mutating func chat(_ event:[String:Any]) throws -> [GlideFunctionStream.Call] {
        typealias Object = [String:Any]
        let invalid = GlideFunctionStream.Failure.invalidEvent
        guard !completed, event["error"] == nil, let id = event["id"] as? String, !id.isEmpty,
              responseID == nil || responseID == id,
              let choices = event["choices"] as? [Object], choices.count == 1,
              let choice = choices.first, let index = choice["index"] as? NSNumber,
              CFGetTypeID(index) != CFBooleanGetTypeID(), index.stringValue == "0",
              let delta = choice["delta"] as? Object,
              delta["role"] == nil || delta["role"] as? String == "assistant"
        else {throw invalid}
        responseID = id
        for key in ["refusal","tool_calls","function_call"] {
            if let value = delta[key], !(value is NSNull) {throw invalid}
        }
        let content = delta["content"]
        guard content == nil || content is NSNull || content is String else {throw invalid}
        let part = content as? String ?? ""
        guard text.count + part.utf8.count <= 2_097_152 else {throw invalid}
        let stop = choice["finish_reason"]
        guard stop == nil || stop is NSNull || stop as? String == "stop" else {throw invalid}
        var calls = try append(part)
        if stop as? String == "stop" {
            if offset < text.count {calls.append(try parse(text.count))}
            guard count > 0 else {throw invalid}
            completed = true
            if var fields = event["usage"] as? Object {
                fields["input_tokens"] = fields["prompt_tokens"]
                fields["output_tokens"] = fields["completion_tokens"]
                fields["input_tokens_details"] = fields["prompt_tokens_details"]
                fields["output_tokens_details"] = fields["completion_tokens_details"]
                usage = GlideResponseUsage(response:["usage":fields])
            }
        }
        return calls
    }

    private static func assistant(_ item:[String:Any])->Bool {
        item["type"] as? String == "message" && item["role"] as? String == "assistant" &&
        (item["phase"] == nil || item["phase"] is NSNull || item["phase"] as? String == "final_answer")
    }

    private mutating func parse(_ end:Int) throws -> GlideFunctionStream.Call {
        try command(text[offset..<end])
    }

    private mutating func command(_ bytes:Data) throws -> GlideFunctionStream.Call {
        guard let obj = try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              obj.count == 3, let index = obj["sequence"] as? NSNumber,
              CFGetTypeID(index) != CFBooleanGetTypeID(), index.stringValue == String(count+1),
              let name = obj["name"] as? String, allowed.contains(name),
              let args = obj["arguments"] as? [String:Any] else {throw GlideFunctionStream.Failure.invalidEvent}
        count += 1
        return .init(id:String(count),name:name,arguments:try JSONSerialization.data(withJSONObject:args))
    }
}
