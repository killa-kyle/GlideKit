// A separate read-only host. Pass allowed running bundle identifiers on the
// command line. The provider can inspect only those exact app instances.
import AppKit
import GlideKit

@main @MainActor struct LiveInspector {
    struct Read: Codable { let sequence: UInt64; let inspect: String }
    struct App: Codable, Sendable, Equatable {
        let bundle: String
        let active: Bool
    }
    enum Failure: Error { case missingScope, ambiguousApp, staleApp, outsideScope }
    typealias Session = GlideProviderSession<[App], String>

    static func emit<T: Encodable>(_ value: T) {
        guard var bytes = try? JSONEncoder().encode(value) else {return}
        bytes.append(10)
        FileHandle.standardOutput.write(bytes)
    }

    static func main() async throws {
        let responses = CommandLine.arguments.dropFirst().first == "--responses"
        let device = CommandLine.arguments.dropFirst().first == "--on-device"
        let ids = Array(CommandLine.arguments.dropFirst(responses || device ? 2 : 1))
        guard !ids.isEmpty, Set(ids).count == ids.count else {throw Failure.missingScope}
        var apps = [String:NSRunningApplication]()
        for id in ids {
            let matches = NSRunningApplication.runningApplications(withBundleIdentifier:id)
            guard matches.count == 1, let app = matches.first else {throw Failure.ambiguousApp}
            apps[id] = app
        }
        func snapshot() throws -> [App] {
            try ids.map { id in
                guard let app = apps[id], !app.isTerminated, app.bundleIdentifier == id else {throw Failure.staleApp}
                return App(bundle:id,active:app.isActive)
            }
        }
        let goal = device ? (readLine() ?? "") : "Inspect the selected running apps"
        guard !goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {throw Failure.missingScope}
        let session = try Session(instruction:goal,targets:{ sample in
            Dictionary(uniqueKeysWithValues:sample.map {($0.bundle,String($0.active))})
        }) { event in
            switch event {
            case .observation(_,_,let apps,_): emit(apps)
            case .delivery(_, .result(let receipt)): emit(receipt)
            default: break
            }
        }
        defer {session.stop()}
        let initial = try snapshot()
        let (frame,_) = try await session.deliver(initial,captured:.now)
        let monitor = Task { @MainActor in
            var last = initial
            while !Task.isCancelled {
                try await Task.sleep(for:.milliseconds(200))
                guard let next = try? snapshot() else {session.stop();return}
                if next != last {
                    _ = try session.observe(next,captured:.now)
                    last = next
                }
            }
        }
        defer {monitor.cancel()}
        var latest:Session.Submission?
        var lastVersion:(UUID,String)?
        var callID:String?
        func makeFeed(_ frame:Session.Frame, _ baseline:[App], first:UInt64) throws -> Session.CommandFeed {
            try session.targetedCommandFeed(on:frame,first:first,decode:{ bytes in
                let read = try JSONDecoder().decode(Read.self,from:bytes)
                guard ids.contains(read.inspect) else {throw Failure.outsideScope}
                return (read.sequence,read.inspect)
            },target:{$0},validate:{ bundle in
                // A focus change matters only for the requested instance.
                let current = try snapshot()
                guard current.first(where:{$0.bundle == bundle}) == baseline.first(where:{$0.bundle == bundle})
                else {throw Failure.staleApp}
            },driver:{ bundle,attempt,_,check in
                try check()
                let current = try snapshot()
                guard let app = current.first(where:{$0.bundle == bundle}),
                      let url = apps[bundle]?.bundleURL, let info = Bundle(url:url),
                      let version = info.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String
                else {throw Failure.staleApp}
                lastVersion = (attempt.id,version)
                emit(["command":attempt.id.uuidString,"bundle":bundle,"active":String(app.active),"version":version])
            },accepted:{ sequence,submission in
                latest = submission
                var ready = ["ready":submission.id.uuidString,"sequence":String(sequence)]
                if let callID {ready["call_id"] = callID}
                emit(ready)
            })
        }
        if device {
            guard #available(macOS 26.0,*) else {throw Failure.missingScope}
            let names = try ids.map {id -> String in
                guard let name = apps[id]?.localizedName else {throw Failure.staleApp}
                return name
            }
            var planner = GlideEngineSession(goal:goal)
            var bound:String?
            var reads = Set<String>()
            var verified = [String]()
            let scope = "Read-only version inspections available: "+names.joined(separator:", ")
            while true {
                let (source,state) = try await session.deliver(snapshot(),captured:.now)
                let facts = ([scope] + verified).joined(separator:"\n")
                let turn = try planner.submit(observation:facts)
                let result = try await GlideDeviceInference.decide(turn,goal:goal,boundApp:bound,
                    readOnly:true,allowsDone:bound != nil)
                let decision = result.decision
                if decision.operation == .done || decision.operation == .blocked {
                    try planner.admit(decision,for:turn)
                    try planner.report(decision.message,for:turn)
                    emit(["result":decision.message,"status":decision.operation.rawValue])
                    break
                }
                // Local routing may name an app to open. Only read its
                // installed version. Never forward an activation or input.
                guard decision.operation == .inspect || decision.operation == .open,
                      decision.actions.isEmpty else {throw Failure.outsideScope}
                let matches = names.indices.filter {names[$0].caseInsensitiveCompare(decision.app) == .orderedSame}
                guard matches.count == 1, let i = matches.first, reads.insert(ids[i]).inserted else {
                    throw Failure.outsideScope
                }
                try planner.admit(.init(operation:.inspect,app:names[i]),for:turn)
                var line = try JSONEncoder().encode(Read(sequence:UInt64(reads.count-1),inspect:ids[i]))
                line.append(10)
                let feed = try makeFeed(source,state,first:UInt64(reads.count-1))
                try feed.append(line)
                try feed.finish()
                guard let latest else {throw Failure.staleApp}
                let receipt = try await latest.value()
                guard let (id,version) = lastVersion, id == receipt.id else {throw Failure.staleApp}
                bound = names[i]
                let lineResult = names[i]+" installed version "+version
                verified.append(lineResult)
                try planner.report(lineResult,for:turn)
            }
            return
        }
        let feed = try makeFeed(frame,initial,first:0)
        defer {feed.cancel()}
        // Keep stdin open across actions. Never block the channel reader
        // while waiting for the next provider record.
        if responses {
            var stream = GlideFunctionStream(allowing:["inspect"])
            for try await line in FileHandle.standardInput.bytes.lines {
                if let call = try stream.receive(Data(line.utf8)) {
                    callID = call.id
                    // Normalize a single object, including pretty-printed arguments.
                    let object = try JSONSerialization.jsonObject(with:call.arguments)
                    var record = try JSONSerialization.data(withJSONObject:object)
                    record.append(10)
                    try feed.append(record)
                }
                if stream.completed {break}
            }
            guard stream.completed else {throw GlideFunctionStream.Failure.closed}
            try feed.finish()
            _ = try await latest?.value()
            return
        }
        var chunk = Data()
        for try await byte in FileHandle.standardInput.bytes {
            chunk.append(byte)
            if byte == 10 || chunk.count == 4096 {
                try feed.append(chunk)
                chunk.removeAll(keepingCapacity:true)
            }
        }
        try feed.append(chunk)
        try feed.finish()
        _ = try await latest?.value()
    }
}
