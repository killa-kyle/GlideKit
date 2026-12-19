import Foundation

/// Runs independently authorized, read-only tool calls while the transport
/// continues receiving events. A host revalidates scope and target per call.
/// Dispatch changes to the desktop through the ordered command feed instead.
public struct GlideInspectionStream:Sendable {
    public typealias Call = GlideFunctionStream.Call
    public typealias Inspect = @Sendable (Call) async throws -> String

    public struct Receipt:Sendable {
        public let call:Call
        public let received:ContinuousClock.Instant
        public let started:ContinuousClock.Instant
        public let finished:ContinuousClock.Instant
        public let output:String
    }

    public let receipts:[Receipt]
    public let completed:ContinuousClock.Instant

    /// Verify that the terminal response describes exactly the tools admitted
    /// on the stream. Never run commands from this redundant terminal copy.
    static func validate(_ response:[String:Any],calls:[Call]) throws {
        guard let output = response["output"] as? [[String:Any]] else {throw GlideContinuousLoop.Failure.invalidEvent}
        let tools = output.filter {$0["type"] as? String == "function_call"}
        guard !calls.isEmpty, tools.count == calls.count else {throw GlideContinuousLoop.Failure.invalidEvent}
        for (item,call) in zip(tools,calls) {
            guard item["call_id"] as? String == call.id, item["status"] as? String == "completed",
                  item["name"] as? String == call.name, let args = item["arguments"] as? String,
                  Data(args.utf8) == call.arguments else {throw GlideContinuousLoop.Failure.invalidEvent}
        }
    }

    func replying(with input:Data) throws -> Data {
        guard let evidence = try JSONSerialization.jsonObject(with:input) as? [[String:Any]], !evidence.isEmpty,
              !evidence.contains(where:{$0["type"] as? String == "function_call_output"})
        else {throw GlideContinuousLoop.Failure.invalidEvent}
        let replies:[[String:Any]] = receipts.map {
            ["type":"function_call_output","call_id":$0.call.id,"output":$0.output]
        }
        return try JSONSerialization.data(withJSONObject:replies + evidence)
    }
}

extension GlideContinuousLoop {
    /// The next exchange on this response automatically includes the ordered
    /// tool outputs before the caller's fresh observations. The caller owns
    /// the full request body for reconnects. A new revision drops these outputs.
    public func inspections(session:URLSession,request:URLRequest,body:Data,
                            incrementalInput:Data,allowing:Set<String>,timeout:Duration = .seconds(40),
                            steeringObserver:GlideResponseSteering.Observer? = nil,
                            inspect:@escaping GlideInspectionStream.Inspect) async throws -> GlideInspectionStream {
        guard case .inspections(let result) = try await receive(session:session,request:request,
            body:body,incrementalInput:incrementalInput,timeout:timeout,
            steeringObserver:steeringObserver,functions:GlideFunctionStream(allowing:allowing),inspect:inspect,tool:nil,progress:{_ in})
        else {throw Failure.invalidEvent}
        return result
    }
}
