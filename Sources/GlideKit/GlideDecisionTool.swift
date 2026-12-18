import Foundation

/// One independent decision per Responses request. The host retains its
/// existing command schema and all admission and execution checks.
public struct GlideDecisionTool:Sendable {
    public enum Failure:Error {case invalidRequest, invalidCompletion}
    public let name:String
    public init(name:String) {self.name = name}

    /// Convert a strict JSON response format to a required, nonparallel tool.
    /// A completed tool item, never an argument delta, commits the decision.
    public func body(_ original:Data) throws -> Data {
        guard !name.isEmpty, name.utf8.count <= 64,
              name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 95 || $0 == 45 }),
              var body = try JSONSerialization.jsonObject(with:original) as? [String:Any],
              body["tools"] == nil, body["tool_choice"] == nil,
              let text = body.removeValue(forKey:"text") as? [String:Any],
              let format = text["format"] as? [String:Any],
              format["type"] as? String == "json_schema", format["strict"] as? Bool == true,
              let schema = format["schema"] as? [String:Any], schema["type"] as? String == "object"
        else {throw Failure.invalidRequest}
        body["tools"] = [["type":"function","name":name,"parameters":schema,"strict":true] as [String:Any]]
        body["tool_choice"] = ["type":"function","name":name]
        body["parallel_tool_calls"] = false
        return try JSONSerialization.data(withJSONObject:body,options:.sortedKeys)
    }

    /// Move the current user update into the previous tool's output. The
    /// host supplies actual delivery results, including rejection or failure.
    /// Keep multimodal parts in order without duplicating screenshots.
    static func reply(to id:String,input:Data) throws -> Data {
        guard !id.isEmpty, let messages = try JSONSerialization.jsonObject(with:input) as? [[String:Any]],
              messages.count == 1, messages[0]["role"] as? String == "user",
              let content = messages[0]["content"] as? [[String:Any]], !content.isEmpty,
              content.contains(where:{$0["type"] as? String == "input_text" && ($0["text"] as? String)?.isEmpty == false})
        else {throw Failure.invalidRequest}
        let result:[String:Any] = ["type":"function_call_output","call_id":id,"output":content]
        return try JSONSerialization.data(withJSONObject:[result])
    }

    /// A bad tail invalidates connection reuse only. Never dispatch its
    /// contents, replay an admitted call, or infer that input was successful.
    static func completion(_ data:Data, matches call:GlideFunctionStream.Call) throws -> String {
        guard let event = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let response = event["response"] as? [String:Any],
              let id = response["id"] as? String, !id.isEmpty,
              let output = response["output"] as? [[String:Any]] else {throw Failure.invalidCompletion}
        let calls = output.filter {$0["type"] as? String == "function_call"}
        guard calls.count == 1, calls[0]["call_id"] as? String == call.id,
              calls[0]["name"] as? String == call.name, calls[0]["status"] as? String == "completed",
              let arguments = calls[0]["arguments"] as? String, Data(arguments.utf8) == call.arguments
        else {throw Failure.invalidCompletion}
        return id
    }
}
