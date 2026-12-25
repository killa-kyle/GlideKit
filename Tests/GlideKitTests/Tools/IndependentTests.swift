import XCTest
@testable import GlideCore

@MainActor private final class PipelineDriver:GlideDriver {
    var holding = true
    var executed = [UInt64]()
    var delivered = [UInt64]()
    func disconnect() {}
    func chat(_ response:String) async -> GlideReceipt {.init("reply","")}
    func handle(_ request:GlideRequest,validateOnly:Bool) async -> GlideReceipt {
        let batch = request.batch!
        executed.append(batch)
        let until = ContinuousClock.now.advanced(by:.seconds(5))
        while holding && !Task.isCancelled && ContinuousClock.now < until {
            try? await Task.sleep(for:.milliseconds(5))
        }
        if Task.isCancelled {return .init("stopped","")}
        if batch == 2 {return .init("reply","Correction")}
        if batch == 10 || batch == 12 {
            let step = GlideCommandResult(id:UUID(),status:batch == 10 ? .skipped : .failed,
                inputIssued:batch == 12,captureToReadyMS:nil,readyToStartMS:0,executionMS:0)
            return .init("stale","Changed",total:1,commands:[step],reason:"content_changed_before_input")
        }
        if batch == 4 {return .init("stale","Target changed")}
        delivered.append(batch)
        return .init("sent","",completed:1,total:1)
    }
}

final class IndependentTests:XCTestCase {
    @MainActor func testIndependentPipeline() async throws {
        typealias Object = [String:Any]
        let driver = PipelineDriver(), input = Pipe(), output = Pipe()
        let server = GlideServer(driver:driver,input:input.fileHandleForReading,output:output.fileHandleForWriting)
        let task = Task {await server.serve()}
        defer {try? input.fileHandleForWriting.close();task.cancel()}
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
        func send(_ method:String,_ id:Int,_ params:Object = [:]) throws {
            var bytes = try JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":id,"method":method,"params":params] as Object)
            bytes.append(10)
            try input.fileHandleForWriting.write(contentsOf:bytes)
        }
        func cancel(_ request: Int) throws {
            // Real notifications carry no JSON-RPC id. Duplicate cancellation
            // must not leak through to a different request.
            let message: Object = ["jsonrpc":"2.0", "method":"notifications/cancelled",
                                   "params":["requestId":request]]
            var bytes = try JSONSerialization.data(withJSONObject: message)
            bytes.append(10)
            try input.fileHandleForWriting.write(contentsOf:bytes)
        }
        func submit(_ number:Int,first:Int,binding:UUID = UUID()) throws {
            let target = ["app":"Test","actions":"press tab","observationID":binding.uuidString]
            try send("tools/call",number,["name":"glide_computer","_meta":["glide/independentFrom":first],
                 "arguments":["includeState":true,"batch":number,"targets":[target]] as Object])
        }
        func expect(_ id:Int,_ state:String? = nil) async throws {
            let line = try await nextLine()
            let message = try XCTUnwrap(try JSONSerialization.jsonObject(with:line) as? Object)
            XCTAssertEqual(message["id"] as? Int,id)
            if let state {
                let result = try XCTUnwrap(message["result"] as? Object)
                let content = try XCTUnwrap(result["structuredContent"] as? Object)
                XCTAssertEqual(content["state"] as? String,state)
            }
        }
        try send("initialize",90)
        try await expect(90)
        for first in [0,2,4,6,8,10,12] {
            driver.holding = true
            let binding = UUID()
            try submit(first,first:first,binding:binding)
            try submit(first+1,first:first,binding:binding)
            try await expect(first+1,"out_of_order")
            try submit(first+1,first:first)
            try send("ping",91)
            try await expect(91)
            XCTAssertEqual(driver.executed.last,UInt64(first))
            if first == 6 || first == 8 {
                let id = first == 6 ? first : first+1
                try cancel(id)
                try cancel(id)
                if first == 6 {try await expect(first,"stopped")}
                try await expect(first+1,"skipped")
                driver.holding = false
                if first == 8 {try await expect(first,"sent")}
            } else {
                driver.holding = false
                try await expect(first,first == 0 ? "sent" : first == 2 ? "reply":"stale")
                try await expect(first+1,first == 0 || first == 10 ? "sent":"skipped")
            }
            if first != 0 && first != 10 {
                try submit(first+2,first:first)
                try await expect(first+2,"out_of_order")
            }
        }
        XCTAssertEqual(driver.executed,[0,1,2,4,6,8,10,11,12])
        XCTAssertEqual(driver.delivered,[0,1,8,11])
        try cancel(6)
        try send("ping",93)
        try await expect(93)
        try input.fileHandleForWriting.close()
        await task.value
    }
}
