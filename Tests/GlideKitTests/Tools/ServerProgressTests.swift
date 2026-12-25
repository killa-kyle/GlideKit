import XCTest
@testable import GlideCore

// Protocol integration with real scheduler events. Hold the first settle
// open until the client has received its result over the pipe.
@MainActor private final class Reader:GlideDriver {
    var release = false
    var finished = false
    var late:GlideCommandProgress?
    func disconnect() {}
    func chat(_ response:String) async -> GlideReceipt { .init("reply","") }
    func handle(_ request:GlideRequest,validateOnly:Bool) async -> GlideReceipt {
        await handle(request,validateOnly:validateOnly,progress:nil)
    }
    func handle(_ request:GlideRequest,validateOnly:Bool,progress:GlideCommandProgress?) async -> GlideReceipt {
        let runtime = GlideExecutionRuntime()
        let previous = late
        late = progress
        let results = try? await runtime.submit(request.targets,settle:{index,_ in
            let deadline = ContinuousClock.now.advanced(by:.seconds(3))
            while index == 0 && !self.release && ContinuousClock.now < deadline {
                try await Task.sleep(for:.milliseconds(5))
            }
        },onEvent:{event in
            guard case .result(let receipt) = event else {return}
            previous?(receipt,2)
            progress?(receipt,2)
            progress?(receipt,2)
        }) {target,_,ticket in
            try ticket.check()
            _ = try FileManager.default.attributesOfItem(atPath:target.app)
        }
        finished = true
        return .init("observed","",commands:results)
    }
}

final class ServerProgressTests:XCTestCase {
    @MainActor func testReceiptsBeforeSettleAndTokenIsolation() async throws {
        typealias Object = [String:Any]
        let reader = Reader(), input = Pipe(), output = Pipe()
        let server = GlideServer(driver:reader,input:input.fileHandleForReading,output:output.fileHandleForWriting)
        let task = Task {await server.serve()}
        defer {try? input.fileHandleForWriting.close();task.cancel()}
        // A second Foundation AsyncBytes pipe can queue behind the server's
        // pending read in this same process. Use a separate client reader.
        func nextLine() async throws -> Data {
            let fd = output.fileHandleForReading.fileDescriptor
            return try await Task.detached {
                var line = Data(), byte:UInt8 = 0
                var source = pollfd(fd:fd,events:Int16(POLLIN),revents:0)
                while poll(&source,1,5000) > 0 && read(fd,&byte,1) == 1 {
                    if byte == 10 {return line}
                    line.append(byte)
                }
                throw CocoaError(.fileReadUnknown)
            }.value
        }
        func send(_ method:String,_ params:Object) throws {
            var data = try JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":1,"method":method,"params":params] as Object)
            data.append(10)
            try input.fileHandleForWriting.write(contentsOf:data)
        }
        try send("initialize",[:])
        _ = try await nextLine()
        for token:Any in ["one",2,false,NSNull()] {
            reader.finished = false
            var params:Object = ["name":"glide_computer","arguments":["targets":[["app":"/"],["app":"/tmp"]]]]
            if !(token is NSNull) {params["_meta"] = ["progressToken":token]}
            try send("tools/call",params)
            let enabled = token is String || token is Int
            reader.release = !enabled
            var ids = [String]()
            while true {
                let line = try await nextLine()
                let message = try XCTUnwrap(try JSONSerialization.jsonObject(with:line) as? Object)
                if let result = message["result"] as? Object {
                    let content = try XCTUnwrap(result["structuredContent"] as? Object)
                    let commands = try XCTUnwrap(content["commands"] as? [Object])
                    XCTAssertEqual(commands.count,2)
                    XCTAssertEqual(ids,enabled ? commands.compactMap{$0["command_id"] as? String} : [])
                    break
                }
                XCTAssertEqual(message["method"] as? String,"notifications/progress")
                let p = try XCTUnwrap(message["params"] as? Object)
                XCTAssertEqual(p["progressToken"] as? AnyHashable,token as? AnyHashable)
                let meta = try XCTUnwrap(p["_meta"] as? Object)
                let receipt = try XCTUnwrap(meta["glide/command"] as? Object)
                ids.append(try XCTUnwrap(receipt["command_id"] as? String))
                XCTAssertEqual(p["progress"] as? Int,ids.count)
                XCTAssertEqual(p["total"] as? Int,2)
                XCTAssertEqual(receipt["status"] as? String,"succeeded")
                if ids.count == 1 {XCTAssertFalse(reader.finished); reader.release = true}
            }
        }
        try input.fileHandleForWriting.close()
        await task.value
    }
}
