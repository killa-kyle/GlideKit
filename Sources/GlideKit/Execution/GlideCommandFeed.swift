import Foundation

extension GlideProviderSession {
    /// One provider stream whose newline-terminated records are independently
    /// final. Never use this for providers that can refuse or revise the whole
    /// response after sending text. The adapter owns decoding and admission.
    @MainActor public final class CommandFeed {
        public enum Failure: Error { case closed, invalidSequence, incompleteRecord, oversizedRecord, reentrant }
        public enum ReplayError:Error { case mixedMode, gap, conflict }
        private var sequential = false
        private var history = Data()
        /// Next byte in a resumable stream. Nil for ordinary append-only feeds.
        public private(set) var nextOffset:Int?
        public typealias Decode = @MainActor (Data) throws -> (sequence:UInt64, command:Command)
        private weak var session:GlideProviderSession?
        private let revision:UUID
        private let frame:Frame
        private var sequence:GlideBatchSequence
        private var buffer = Data()
        private var consuming = false
        public typealias Validation = @MainActor (Command) throws -> Void
        public typealias LiveDecode = @MainActor (Data) throws -> (sequence:UInt64, observation:UUID, command:Command)
        fileprivate typealias Record = (sequence:UInt64, observation:UUID?, command:Command)
        fileprivate typealias Check = @MainActor (Frame,Command) throws -> Void
        fileprivate typealias Dispatch = @MainActor (Frame,Command,GlideCommandBatch.Attempt,GlideInterruption.Ticket) async throws -> Void
        private let decode:@MainActor (Data) throws -> Record
        private let validate:Check
        private let driver:Dispatch
        private let accepted:@MainActor (UInt64,Frame,Submission) -> Void
        private let stale:@MainActor (UInt64,UUID) -> Void

        fileprivate init(_ session:GlideProviderSession, frame:Frame, first:UInt64,
                         decode:@escaping @MainActor (Data) throws -> Record,
                         validate:@escaping Check, driver:@escaping Dispatch,
                         stale:@escaping @MainActor (UInt64,UUID) -> Void,
                         accepted:@escaping @MainActor (UInt64,Frame,Submission) -> Void) {
            self.stale = stale
            self.session = session
            self.revision = session.revision
            self.frame = frame
            self.sequence = GlideBatchSequence(first:first)
            self.decode = decode
            self.validate = validate
            self.driver = driver
            self.accepted = accepted
        }

        private func current() throws -> GlideProviderSession {
            guard let session else {throw Failure.closed}
            try session.validateFeed(frame,revision:revision)
            return session
        }

        /// Accept arbitrary byte boundaries, including inside UTF-8 scalars.
        /// Publish every accepted ID immediately, even if a later record in
        /// this chunk fails. A failed feed cannot be resumed or replayed.
        public func append(_ bytes:Data) throws {
            try consume(bytes,offset:nil)
        }

        /// Use absolute byte offsets for a provider that may resume by
        /// retransmitting any prefix of this same logical stream. Keep exact
        /// bytes until finish/cancel. A different generation needs a new feed.
        public func append(_ bytes:Data,at offset:Int) throws {
            try consume(bytes,offset:offset)
        }

        private func consume(_ bytes:Data,offset:Int?) throws {
            guard !consuming else {throw Failure.reentrant}
            consuming = true
            defer {consuming = false}
            do {
                _ = try current()
                var start = bytes.startIndex
                if let offset {
                    guard !sequential else {throw ReplayError.mixedMode}
                    guard offset >= 0, offset <= history.count else {throw ReplayError.gap}
                    let overlap = min(history.count-offset,bytes.count)
                    guard history[offset..<(offset+overlap)].elementsEqual(bytes.prefix(overlap))
                    else {throw ReplayError.conflict}
                    start += overlap
                    history.append(contentsOf:bytes[start...])
                    nextOffset = history.count
                } else {
                    guard nextOffset == nil else {throw ReplayError.mixedMode}
                    sequential = true
                }
                while start < bytes.endIndex {
                    let end = bytes[start...].firstIndex(of:10) ?? bytes.endIndex
                    guard end - start <= 2_097_152 - buffer.count else {throw Failure.oversizedRecord}
                    buffer.append(contentsOf:bytes[start..<end])
                    guard end != bytes.endIndex else {return}
                    start = bytes.index(after:end)
                    if buffer.last == 13 {buffer.removeLast()}
                    if buffer.isEmpty {continue}
                    _ = try current()
                    let record = try decode(buffer)
                    guard sequence.admit(record.sequence) else {throw Failure.invalidSequence}
                    let owner = try current()
                    let source:Frame
                    if let requested = record.observation {
                        guard let delivered = owner.deliveredFrame, delivered.id == requested else {
                            // Consume the sequence even on rejection. A late decision
                            // must never be silently rebound to a different scene.
                            buffer.removeAll(keepingCapacity:true)
                            stale(record.sequence,requested)
                            continue
                        }
                        source = delivered
                    } else {source = frame}
                    try validate(source,record.command)
                    let update = try current().begin(on:source)
                    // Keep the exact source alive across queueing and EOF.
                    let receipt = try update.submit(record.command) { [validate,driver] command,attempt,ticket in
                        try ticket.check()
                        try validate(source,command)
                        try await driver(source,command,attempt,ticket)
                    }
                    buffer.removeAll(keepingCapacity:true)
                    accepted(record.sequence,source,receipt)
                }
            } catch {
                cancel()
                throw error
            }
        }

        /// EOF is never an implicit command delimiter.
        public func finish() throws {
            guard !consuming else {throw Failure.reentrant}
            defer {cancel()}
            guard session != nil else {throw Failure.closed}
            guard buffer.isEmpty else {throw Failure.incompleteRecord}
        }

        /// Discard only unfinished bytes. Use session.steer or stop to
        /// interrupt previously admitted commands and drain their receipts.
        public func cancel() {
            session = nil
            history = Data()
            buffer = Data()
        }
    }

    /// Enforce the observation binding at admission and again at driver entry.
    /// Use the supplied check after suspension just before issuing input.
    /// The host must also check live state that has not reached observe yet.
    public func targetedCommandFeed(on frame:Frame, first:UInt64 = 0,
                            decode:@escaping CommandFeed.Decode,
                            target:@escaping @MainActor (Command) -> String,
                            validate:@escaping CommandFeed.Validation = {_ in},
                            driver:@escaping @MainActor (Command, GlideCommandBatch.Attempt,
                                  GlideInterruption.Ticket, @MainActor () throws -> Void) async throws -> Void,
                            accepted:@escaping @MainActor (UInt64,Submission) -> Void) throws -> CommandFeed {
        let check:CommandFeed.Validation = { [weak self] command in
            guard let self else {throw Channel.Failure.closed}
            try self.requireTarget(target(command),on:frame)
            try validate(command)
        }
        return try commandFeed(on:frame,first:first,decode:decode,validate:check,
            driver:{ command,attempt,ticket in
                try await driver(command,attempt,ticket) {
                    try ticket.check()
                    try check(command)
                }
            },accepted:accepted)
    }

    /// One long-lived provider stream. Echo the UUID received in observation
    /// feedback on each independently final record. Stale records consume their
    /// sequence without admission. A changed target still invalidates queued work.
    public func liveCommandFeed(first:UInt64 = 0,decode:@escaping CommandFeed.LiveDecode,
        target:@escaping @MainActor (Command) -> String,
        validate:@escaping @MainActor (Frame,Command) throws -> Void = {_,_ in},
        driver:@escaping @MainActor (Command,GlideCommandBatch.Attempt,GlideInterruption.Ticket,
                                     @MainActor () throws -> Void) async throws -> Void,
        stale:@escaping @MainActor (UInt64,UUID) -> Void,
        accepted:@escaping @MainActor (UInt64,Frame,Submission) -> Void) throws -> CommandFeed {
        guard let start = deliveredFrame else {throw Channel.Failure.changedFrame}
        try validateFeed(start,revision:revision)
        let check:CommandFeed.Check = { [weak self] source,command in
            guard let self else {throw Channel.Failure.closed}
            try self.requireTarget(target(command),on:source)
            try validate(source,command)
        }
        return CommandFeed(self,frame:start,first:first,decode:{ data in
            let row = try decode(data)
            return (row.sequence,row.observation,row.command)
        },validate:check,driver:{ source,command,attempt,ticket in
            try await driver(command,attempt,ticket) {
                try ticket.check()
                try check(source,command)
            }
        },stale:stale,accepted:accepted)
    }

    public func commandFeed(on frame:Frame, first:UInt64 = 0,
                            decode:@escaping CommandFeed.Decode,
                            validate:@escaping CommandFeed.Validation = {_ in},
                            driver:@escaping Handler,
                            accepted:@escaping @MainActor (UInt64,Submission) -> Void) throws -> CommandFeed {
        try validateFeed(frame,revision:revision)
        return CommandFeed(self,frame:frame,first:first,decode:{ data in
            let row = try decode(data)
            return (row.sequence,nil,row.command)
        },validate:{ _,command in try validate(command) },
        driver:{ _,command,attempt,ticket in try await driver(command,attempt,ticket) },
        stale:{ _,_ in },accepted:{ sequence,_,job in accepted(sequence,job) })
    }
}
