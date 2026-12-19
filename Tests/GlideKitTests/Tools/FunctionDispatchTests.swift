import XCTest
@testable import GlideKit

final class FunctionDispatchTests:XCTestCase {
    private func data(_ object:[String:Any]) -> Data {try! JSONSerialization.data(withJSONObject:object)}
    private func tool(_ id:String) -> [String:String] {
        ["type":"function_call","name":"write","id":"item-"+id,"call_id":id,"arguments":"{}","status":"completed"]
    }
    @MainActor func testCommitsAndReceiptsPrecedeTerminal() async throws {
        let (events,source) = AsyncThrowingStream<Data,Error>.makeStream()
        var results = [String]()
        source.yield(data(["type":"response.created","response":["id":"a"]]))
        source.yield(data(["type":"response.output_item.done","output_index":0,"item":tool("1")]))
        let deadline = Task {
            try await Task.sleep(for:.seconds(3))
            source.finish()
        }
        defer {deadline.cancel()}
        _ = try await GlideFunctionStream.dispatch(events:events,allowing:["write"],scheduler:GlideCommandScheduler(),
            perform:{$0.id},receipt:{ result in
                results.append(result.result)
                if result.result == "1" {
                    source.yield(self.data(["type":"response.output_item.done","output_index":1,"item":self.tool("2")]))
                } else {
                    let response:[String:Any] = ["id":"a","status":"completed","output":[self.tool("1"),self.tool("2")]]
                    source.yield(self.data(["type":"response.completed","response":response]))
                }
            })
        XCTAssertEqual(results,["1","2"])
    }

    @MainActor func testFailureStopsQueuedInput() async throws {
        let (events,source) = AsyncThrowingStream<Data,Error>.makeStream()
        source.yield(data(["type":"response.created","response":["id":"a"]]))
        for index in 0...1 {
            source.yield(data(["type":"response.output_item.done","output_index":index,"item":tool(String(index))]))
        }
        var calls = [String]()
        do {
            _ = try await GlideFunctionStream.dispatch(events:events,allowing:["write"],scheduler:GlideCommandScheduler(),
                perform:{call in calls.append(call.id);throw CancellationError()},receipt:{_ in XCTFail()})
            XCTFail()
        } catch is CancellationError {}
        XCTAssertEqual(calls,["0"])
    }
}
