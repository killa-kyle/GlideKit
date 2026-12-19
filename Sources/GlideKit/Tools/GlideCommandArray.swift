import Foundation

/// Opt-in for a single Responses tool with {"commands":[{...}, ...]}.
/// Each object is an irrevocable independent operation. Delimiters inside
/// strings and nested containers never close an outer command.
struct GlideCommandArray:Sendable {
    typealias Call = GlideFunctionStream.Call
    let name:String
    private var item:String?
    private var callID:String?
    private var index:Int?
    private var buffer = Data()
    private var count = 0
    private var depth = 0
    private var quoted = false
    private var escaped = false
    private var begin = 0
    private enum Phase {case header, object, body, delimiter, closing, end}
    private var phase = Phase.header
    private var finished = false

    init(_ name:String) {self.name = name}

    mutating func receive(_ data:Data,completed:Call?) throws -> [Call] {
        let invalid = GlideFunctionStream.Failure.invalidEvent
        guard let event = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {throw invalid}
        switch event["type"] as? String {
        case "response.output_item.added":
            guard let info = event["item"] as? [String:Any] else {throw invalid}
            if info["type"] as? String != "function_call" {return []}
            guard item == nil, let id = info["id"] as? String, !id.isEmpty,
                  let call = info["call_id"] as? String, !call.isEmpty,
                  let n = event["output_index"] as? Int, n >= 0,
                  let tool = info["name"] as? String, info["arguments"] as? String == ""
            else {throw invalid}
            item = id
            index = n
            if tool == name {callID = call}
        case "response.function_call_arguments.delta":
            guard let item, !finished, event["item_id"] as? String == item,
                  event["output_index"] as? Int == index, let delta = event["delta"] as? String else {throw invalid}
            if callID != nil {return try append(Data(delta.utf8))}
        case "response.output_item.done":
            guard let completed else {return []}
            guard !finished, let item, (event["item"] as? [String:Any])?["id"] as? String == item,
                  event["output_index"] as? Int == index else {throw invalid}
            finished = true
            if callID == nil && completed.name != name {return [completed]}
            guard completed.name == name, completed.id == callID else {throw invalid}
            let calls = buffer.isEmpty ? try append(completed.arguments) : []
            guard phase == .end, count > 0, buffer == completed.arguments else {throw invalid}
            return calls
        case "response.completed":
            guard finished else {throw invalid}
        default:break
        }
        return []
    }

    // Structured assistant text uses the same object boundaries as a
    // function argument array. Its envelope is validated by GlideCommandLines.
    mutating func objects(_ fragment:Data) throws -> [Data] {
        callID = "text"
        return try append(fragment).map(\.arguments)
    }
    var complete:Bool {phase == .end && count > 0}

    private mutating func append(_ fragment:Data) throws -> [Call] {
        let invalid = GlideFunctionStream.Failure.invalidEvent
        guard let callID, buffer.count + fragment.count <= 2_097_152 else {throw invalid}
        var calls = [Call]()
        for byte in fragment {
            buffer.append(byte)
            if phase != .body && [9,10,13,32].contains(byte) {continue}
            switch phase {
            case .header:
                if byte == 91 {
                    guard let header = try JSONSerialization.jsonObject(with:buffer+Data("]}".utf8)) as? [String:[String]],
                          header.count == 1, header["commands"] == [] else {throw invalid}
                    phase = .object
                }
            case .object:
                guard byte == 123 else {throw invalid}
                begin = buffer.count-1
                depth = 1
                phase = .body
            case .body:
                if escaped {escaped = false;continue}
                if quoted && byte == 92 {escaped = true;continue}
                if byte == 34 {quoted.toggle();continue}
                if quoted {continue}
                if byte == 123 || byte == 91 {depth += 1}
                if byte == 125 || byte == 93 {depth -= 1}
                if depth == 0 {
                    let bytes = Data(buffer[begin...])
                    guard try JSONSerialization.jsonObject(with:bytes) is [String:Any] else {throw invalid}
                    count += 1
                    calls.append(.init(id:callID+"#"+String(count),name:name,arguments:bytes))
                    phase = .delimiter
                }
            case .delimiter:
                guard byte == 44 || byte == 93 else {throw invalid}
                phase = byte == 44 ? .object : .closing
            case .closing:
                guard byte == 125 else {throw invalid}
                phase = .end
            case .end:throw invalid
            }
        }
        return calls
    }
}
