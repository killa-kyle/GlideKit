// A separate read-only host. Pass allowed running bundle identifiers on the
// command line. The provider can inspect only those exact app instances.
import AppKit
import FoundationModels
#if canImport(GlideKit)
import GlideKit
#endif
#if !GLIDE_EMBED_INSPECTOR
@main struct InspectorEntry {
    static func main() async {await LiveInspector.main()}
}
#endif
@MainActor struct LiveInspector {
    /// Host-owned authentication and transport. The provider only gets
    /// the instruction, allowed names and independently verified readings.
    struct Provider {
        let select:@MainActor (String,[String]) throws -> GlideInspectionSelection
        var received:(@MainActor (String,String) throws -> Void)? = nil
        let summarize:@MainActor (String,[String:String]) async throws -> GlideDecision
    }

    struct Read: Codable { let sequence: UInt64; let inspect: String }
    struct LiveRead:Codable { let sequence:UInt64; let observation:UUID; let inspect:String }
    struct Snapshot:Encodable { let observation:UUID; let apps:[App] }
    struct App: Codable, Sendable, Equatable {
        let bundle: String
        let active: Bool
        let version:String?
    }
    enum Failure: Error { case missingScope, ambiguousApp, staleApp, outsideScope }
    typealias Session = GlideProviderSession<[App], String>

    static func emit<T: Encodable>(_ value: T) {
        guard var bytes = try? JSONEncoder().encode(value) else {return}
        bytes.append(10)
        FileHandle.standardOutput.write(bytes)
    }

    static func main() async {
        do {try await run()}
        catch {
            emit(["status":"error","reason":String(describing:type(of:error))])
            exit(1)
        }
    }

    static func run(provider:Provider? = nil, scope:[String]? = nil) async throws {
        let offsets = CommandLine.arguments.dropFirst().first == "--live-offsets"
        var socket:GlideDuplexSocket?
        if CommandLine.arguments.dropFirst().first == "--socket" {
            guard let address = ProcessInfo.processInfo.environment["GLIDE_PROVIDER_SOCKET"],
                  let url = URL(string:address) else {throw Failure.missingScope}
            socket = try GlideDuplexSocket(request:URLRequest(url:url))
        }
        defer {socket?.cancel()}
        func publish<T:Encodable>(_ value:T) {
            emit(value)
            socket?.publish(value)
        }
        let live = socket != nil || offsets || CommandLine.arguments.dropFirst().first == "--live"
        let responses = CommandLine.arguments.dropFirst().first == "--responses"
        let device = provider != nil || CommandLine.arguments.dropFirst().first == "--on-device"
        let requireAll = provider != nil || device && CommandLine.arguments.dropFirst(2).first == "--require-all"
        let ids = scope ?? Array(CommandLine.arguments.dropFirst(requireAll ? 3 : (live || responses || device ? 2 : 1)))
        guard !ids.isEmpty, Set(ids).count == ids.count else {throw Failure.missingScope}
        var apps = [String:NSRunningApplication]()
        for id in ids {
            let matches = NSRunningApplication.runningApplications(withBundleIdentifier:id)
            guard matches.count == 1, let app = matches.first else {throw Failure.ambiguousApp}
            apps[id] = app
        }
        var summarizeVersions = false
        func version(_ id:String) throws -> String {
            guard let app = apps[id], !app.isTerminated, app.bundleIdentifier == id,
                  let url = app.bundleURL,
                  let data = try? Data(contentsOf:url.appendingPathComponent("Contents/Info.plist")),
                  let info = try PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any],
                  let version = info["CFBundleShortVersionString"] as? String,
                  !version.contains(where: { $0.isNewline }) else {throw Failure.staleApp}
            return version
        }
        func snapshot() throws -> [App] {
            try ids.map { id in
                guard let app = apps[id], !app.isTerminated, app.bundleIdentifier == id else {throw Failure.staleApp}
                return App(bundle:id,active:app.isActive,version:summarizeVersions ? try version(id) : nil)
            }
        }
        let goal = device ? (readLine() ?? "") : "Inspect the selected running apps"
        guard !goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {throw Failure.missingScope}
        var delivered = [App]()
        var refresh:(() -> Void)?
        let session = try Session(instruction:goal,targets:{ sample in
            var signatures = Dictionary(uniqueKeysWithValues:sample.map {($0.bundle,String($0.active))})
            for app in sample {
                if let version = app.version {signatures["version:"+app.bundle] = version}
            }
            return signatures
        }) { event in
            switch event {
            case .observation(_,let frame,let apps,_):
                if live || device {
                    delivered = apps
                    publish(Snapshot(observation:frame.id,apps:apps))
                } else {publish(apps)}
            case .delivery(_, .result(let receipt)):
                publish(receipt)
                refresh?()
            default: break
            }
        }
        if live {
            refresh = { [weak session] in
                guard let session else {return}
                do {_ = try session.observe(snapshot(),captured:.now)}
                catch {session.stop();socket?.cancel()}
            }
        }
        defer {session.stop();socket?.cancel()}
        let initial = try snapshot()
        let (frame,_) = try await session.deliver(initial,captured:.now)
        var last = initial
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                try await Task.sleep(for:.milliseconds(200))
                guard let next = try? snapshot() else {session.stop();socket?.cancel();return}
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
                publish(["command":attempt.id.uuidString,"bundle":bundle,"active":String(app.active),"version":version])
            },accepted:{ sequence,submission in
                latest = submission
                var ready = ["ready":submission.id.uuidString,"sequence":String(sequence)]
                if let callID {ready["call_id"] = callID}
                publish(ready)
            })
        }
        let feed:Session.CommandFeed
        if live || device {
            feed = try session.liveCommandFeed(decode:{ data in
                let read = try JSONDecoder().decode(LiveRead.self,from:data)
                guard ids.contains(read.inspect) else {throw Failure.outsideScope}
                return (read.sequence,read.observation,read.inspect)
            },target:{$0},validate:{ _,bundle in
                guard let baseline = delivered.first(where:{$0.bundle == bundle}),
                      try snapshot().first(where:{$0.bundle == bundle}) == baseline else {throw Failure.staleApp}
            },driver:{ bundle,attempt,_,check in
                try check()
                guard let app = apps[bundle], let url = app.bundleURL,
                      let version = Bundle(url:url)?.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String
                else {throw Failure.staleApp}
                lastVersion = (attempt.id,version)
                publish(["command":attempt.id.uuidString,"bundle":bundle,"active":String(app.isActive),"version":version])
            },stale:{ sequence,id in
                publish(["stale":id.uuidString,"sequence":String(sequence)])
            },accepted:{ sequence,source,job in
                latest = job
                publish(["ready":job.id.uuidString,"sequence":String(sequence),
                      "observation":source.id.uuidString,"captureToAdmission":String(describing:source.captured.duration(to:.now))])
            })
        } else {feed = try makeFeed(frame,initial,first:0)}
        defer {feed.cancel()}
        if let socket {
            try await socket.run(admit:{try feed.append($0)},drain:{
                try feed.finish()
                _ = try await latest?.value()
            })
            return
        }
        if device {
            if provider == nil {guard #available(macOS 26.0,*) else {throw Failure.missingScope}}
            let names = try ids.map {id -> String in
                guard let name = apps[id]?.localizedName else {throw Failure.staleApp}
                return name
            }
            guard Set(names).count == ids.count else {throw Failure.ambiguousApp}
            var planner = GlideEngineSession(goal:goal)
            var bound:String?
            var reads = Set<String>()
            var verified = [String:String]()
            var sequence:UInt64 = 0
            var selection:GlideInspectionSelection?
            defer {selection?.cancel()}
            let combined = provider != nil || requireAll && names.count > 1 && names.count <= 12 &&
                GlideInspectionRouter.candidates(goal:goal,running:names,ignoringCase:true).count == names.count
            var firstRead:ContinuousClock.Instant?
            while true {
                let remaining = names.filter {verified[$0] == nil}
                let scope = "Only these unread applications are available for inspection: "+remaining.joined(separator:", ")
                let source:Session.Frame
                do {
                    summarizeVersions = verified.count == ids.count
                    last = try snapshot()
                    source = try await session.deliver(last,captured:.now).0
                    try session.requireDelivered(source)
                } catch Session.Channel.Failure.changedFrame {continue}
                let facts = ([scope] + verified.keys.sorted().map { $0+" installed version "+(verified[$0] ?? "") }).joined(separator:"\n")
                let complete = verified.count == ids.count
                let turn = try planner.submit(observation:facts+(!requireAll || complete ? "" : "\nRequired evidence still missing. Inspect another requested app from the unread list."))
                let dependencies = complete ? Set(ids.map {"version:"+$0}) : nil
                let decision:GlideDecision
                do {
                    decision = try await session.infer(on:source,reading:dependencies) {
                        publish(["inference":source.id.uuidString,"phase":complete ? "summary" : "selection"])
                        if complete {
                            if let pass = selection {
                                guard try await pass.next() == nil else {throw Failure.staleApp}
                                if let firstRead, let finished = pass.finishedAt {
                                    publish(["firstReadLead":String(describing:firstRead.duration(to:finished))])
                                }
                                selection = nil
                            }
                            let versions = GlideSourceReadings(verified)
                            let labels = Dictionary(uniqueKeysWithValues:versions.sources.map {
                                ($0,versions.entries(for:$0).first?.id ?? "")
                            })
                            return try await versions.conclude(labels:labels,refresh:{
                                var current = [String:String]()
                                for (index,id) in ids.enumerated() {
                                    current[names[index]] = try version(id)
                                }
                                return current
                            },select:{ _,rows in rows.count == 1 ? rows.values.first : nil },
                              summarize:{ readings in
                                if let provider {return try await provider.summarize(goal,readings)}
                                guard #available(macOS 26.0,*) else {throw Failure.missingScope}
                                return try await GlideDeviceInference.summarize(goal:goal,readings:readings)
                              })
                        }
                        if combined {
                            if selection == nil {
                                if let provider {selection = try provider.select(goal,remaining)}
                                else {
                                    guard #available(macOS 26.0,*) else {throw Failure.missingScope}
                                    selection = try GlideDeviceInference.inspections(goal:goal,allowed:remaining)
                                }
                            }
                            guard let name = try await selection?.next() else {
                                return .init(operation:.blocked,message:"Missing a required source selection.")
                            }
                            return .init(operation:.inspect,app:name)
                        } else {
                            guard #available(macOS 26.0,*) else {throw Failure.missingScope}
                            return try await GlideDeviceInference.propose(turn,goal:goal,boundApp:bound,
                                readOnly:true,allowsDone:bound != nil && !requireAll,unreadSources:remaining).decision
                        }
                    }
                    try session.requireEvidence(source,reading:dependencies)
                } catch Session.Channel.Failure.changedFrame {
                    publish(["retired":source.id.uuidString])
                    // No command ran. Carry only independently verified versions.
                    selection?.cancel()
                    selection = nil
                    firstRead = nil
                    planner = GlideEngineSession(goal:goal)
                    continue
                }
                if complete, decision.operation != .done && decision.operation != .blocked {throw Failure.outsideScope}
                if complete || decision.operation == .done || decision.operation == .blocked {
                    try planner.admit(decision,for:turn)
                    try planner.report(decision.message,for:turn)
                    publish(["result":decision.message,"status":decision.operation.rawValue])
                    break
                }
                // Local routing may name an app to open. Only read its
                // installed version. Never forward an activation or input.
                guard decision.operation == .inspect || decision.operation == .open,
                      decision.actions.isEmpty else {throw Failure.outsideScope}
                let matches = names.indices.filter {names[$0].caseInsensitiveCompare(decision.app) == .orderedSame}
                guard matches.count == 1, let i = matches.first, reads.insert(ids[i]).inserted else {
                    publish(["status":"blocked","result":"The requested source was unavailable or already inspected."])
                    break
                }
                try planner.admit(.init(operation:.inspect,app:names[i]),for:turn)
                var line = try JSONEncoder().encode(LiveRead(sequence:sequence,observation:source.id,inspect:ids[i]))
                sequence += 1
                line.append(10)
                latest = nil
                try feed.append(line)
                guard let latest else {throw Failure.staleApp}
                let receipt = try await latest.value()
                if firstRead == nil {firstRead = .now}
                guard let (id,version) = lastVersion, id == receipt.id else {throw Failure.staleApp}
                bound = names[i]
                let lineResult = names[i]+" installed version "+version
                try provider?.received?(names[i],lineResult)
                verified[names[i]] = version
                try planner.report(lineResult,for:turn)
            }
            try feed.finish()
            return
        }
        // Keep stdin open across actions. Never block the channel reader
        // while waiting for the next provider record.
        if offsets {
            struct Chunk:Decodable {let offset:Int; let bytes:Data}
            for try await line in FileHandle.standardInput.bytes.lines {
                let chunk = try JSONDecoder().decode(Chunk.self,from:Data(line.utf8))
                try feed.append(chunk.bytes,at:chunk.offset)
                if let next = feed.nextOffset {publish(["nextOffset":next])}
            }
            try feed.finish()
            _ = try await latest?.value()
            return
        }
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
