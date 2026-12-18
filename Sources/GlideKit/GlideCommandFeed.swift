import Foundation

extension GlideProviderSession {
    /// One provider stream whose newline-terminated records are independently
    /// final. Never use this for providers that can refuse or revise the whole
    /// response after sending text. The adapter owns decoding and admission.
    @MainActor public final class CommandFeed {
        public enum Failure: Error { case closed, invalidSequence, incompleteRecord, oversizedRecord, reentrant }
        public typealias Decode = @MainActor (Data) throws -> (sequence:UInt64, command:Command)
        private weak var session:GlideProviderSession?
        private let revision:UUID
        private let frame:Frame
        private var sequence:GlideBatchSequence
        private var buffer = Data()
        private var consuming = false
        private let decode:Decode
        private let driver:Handler
        private let accepted:@MainActor (UInt64,Submission) -> Void

        fileprivate init(_ session:GlideProviderSession, frame:Frame, first:UInt64,
                         decode:@escaping Decode, driver:@escaping Handler,
                         accepted:@escaping @MainActor (UInt64,Submission) -> Void) {
            self.session = session
            self.revision = session.revision
            self.frame = frame
            self.sequence = GlideBatchSequence(first:first)
            self.decode = decode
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
            guard !consuming else {throw Failure.reentrant}
            consuming = true
            defer {consuming = false}
            do {
                _ = try current()
                var start = bytes.startIndex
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
                    let update = try current().begin(on:frame)
                    let receipt = try update.submit(record.command,driver:driver)
                    buffer.removeAll(keepingCapacity:true)
                    accepted(record.sequence,receipt)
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
            buffer = Data()
        }
    }

    public func commandFeed(on frame:Frame, first:UInt64 = 0,
                            decode:@escaping CommandFeed.Decode,
                            driver:@escaping Handler,
                            accepted:@escaping @MainActor (UInt64,Submission) -> Void) throws -> CommandFeed {
        try validateFeed(frame,revision:revision)
        return CommandFeed(self,frame:frame,first:first,decode:decode,driver:driver,accepted:accepted)
    }
}
