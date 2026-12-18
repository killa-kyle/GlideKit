import Foundation

/// Optional first-read provider. The service chooses an index, never a command,
/// window title or free-form destination. Hosts must revalidate before admission.
public struct GlideInspectionRouter: Sendable {
    public struct Selection: Sendable {
        public let decision: GlideDecision
        public let followingRead: GlideDecision?
        public let outcome: GlideEngineCommand.Outcome
    }
    private let endpoint: URL
    private let bearer: String
    public init?(endpoint:URL, bearer:String) {
        guard endpoint.scheme == "https", endpoint.host != nil, endpoint.user == nil,
              endpoint.password == nil, !bearer.isEmpty, !bearer.contains(where:{$0.isWhitespace}) else {return nil}
        self.endpoint = endpoint
        self.bearer = bearer
    }

    private final class Direct: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session:URLSession,task:URLSessionTask,
                        willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,
                        completionHandler:@escaping @Sendable (URLRequest?)->Void) {completionHandler(nil)}
    }
    private static let client = URLSession(configuration:.ephemeral,delegate:Direct(),delegateQueue:nil)

    /// Only explicit names are eligible. No inventory of unrelated apps is sent.
    /// Hosts that already resolve dictated app names without case can opt in.
    /// Preserve localized spelling and reject duplicate names even across case.
    public static func candidates(goal:String, running:[String], ignoringCase:Bool = false) -> [String] {
        running.filter { name in
            guard !name.isEmpty, running.filter({$0.caseInsensitiveCompare(name) == .orderedSame}).count == 1 else {return false}
            let pattern = #"(?<![\w.-])"# + NSRegularExpression.escapedPattern(for:name) + #"(?![\w-]|\.\w)"#
            return goal.range(of:pattern,options:ignoringCase ? [.caseInsensitive,.regularExpression] : .regularExpression) != nil
        }.sorted()
    }

    /// Return nil on ambiguity, an expired deadline or unavailable service.
    /// Only the current goal and eligible names enter this request.
    public func inspect(goal:String,running:[String],ignoringCase:Bool = false) async throws -> Selection? {
        let names = Self.candidates(goal:goal,running:running,ignoringCase:ignoringCase)
        guard (1...12).contains(names.count), !Task.isCancelled else {return nil}
        let choices = Dictionary(uniqueKeysWithValues:names.enumerated().map { ("c\($0.offset)",$0.element) })
        var questions:[[String:Any]] = [
            ["id":"source","type":"choice","instructions":"Which running app holds the first information the user asks to read? Choose the source named first for independent reads. Later edits or reasoning do not prevent a read. Defer if input is needed before any read.",
             "criteria":choices.merging(["defer":"No directly readable named source"]){a,_ in a}],
            ["id":"effect","type":"choice","instructions":"Classify the final deliverable, not intermediate app reads. The latest user instruction wins.",
             "criteria":["edit":"Replace or edit existing content","read":"Answer a question or report findings only, including read-only comparisons. No requested edits.","defer":"Write into a blank editor, perform a series of checks, other or uncertain"]]
        ]
        if names.count == 2 {
            questions.append(["id":"batch","type":"choice","instructions":"Does the answer require reading the current contents of both named applications? 'Then' indicates order, not a dependency. If one app is needed only conditionally, defer.",
                "criteria":["independent":"Both existing sources can be read independently now, even if editing later.","defer":"Input or navigation needed before reading both, conditional read, or only one source needed."]])
        }
        let args:[String:Any] = ["state":goal,"questions":questions]
        let params:[String:Any] = ["name":"jev_classify","arguments":args]
        var request = URLRequest(url:endpoint,timeoutInterval:0.65)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer "+bearer,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("application/json, text/event-stream",forHTTPHeaderField:"Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":1,"method":"tools/call","params":params])
        let (data,response) = try await Self.client.data(for:request)
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {return nil}
        let payload:Data
        if response.mimeType == "text/event-stream" {
            guard let line = String(decoding:data,as:UTF8.self).split(separator:"\n").first(where:{$0.hasPrefix("data:")}) else {return nil}
            payload = Data(line.dropFirst(5).utf8)
        } else {payload = data}
        guard let packet = try JSONSerialization.jsonObject(with:payload) as? [String:Any],
              packet["id"] as? Int == 1, packet["error"] == nil,
              let result = packet["result"] as? [String:Any], result["isError"] as? Bool != true,
              let text = (result["content"] as? [[String:Any]])?.first?["text"] as? String else {return nil}
        struct Answer:Decodable {let choice:String; let confidence:Double}
        struct Reply:Decodable {let answers:[String:Answer]}
        let answers = try JSONDecoder().decode(Reply.self,from:Data(text.utf8)).answers
        guard let source = answers["source"], (0.7...1).contains(source.confidence),
              let name = choices[source.choice], let effect = answers["effect"],
              (0.8...1).contains(effect.confidence), ["edit","read"].contains(effect.choice) else {return nil}
        var second:GlideDecision?
        if names.count == 2, let batch = answers["batch"],
           batch.choice == "independent", (0.85...1).contains(batch.confidence),
           let other = names.first(where:{$0 != name}) {
            second = .init(operation:.inspect,app:other)
        }
        return Selection(decision:.init(operation:.inspect,app:name),followingRead:second,outcome:effect.choice == "edit" ? .input : .observe)
    }
}
