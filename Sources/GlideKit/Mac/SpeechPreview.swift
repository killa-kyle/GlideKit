import AppKit

/// A short-lived, local AX observation. Only local press and toggle choices can skip
/// the initial scan. TaskScreen.execute still compares a fresh tree and node.
@MainActor public struct SpeechPreview {
    let scope:[String]
    let windows:[DesktopWindow]
    let state:TaskScreen
    let gate:LocalActionGate
    let captured:ContinuousClock.Instant

    public init(scope:[String]) throws {
        self.scope = scope
        captured = .now
        let deadline = captured.advanced(by:.milliseconds(80))
        windows = try scope.map { key in
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier:key)
            guard apps.count == 1, ContinuousClock.now < deadline else {throw CancellationError()}
            return try DesktopWindow(apps[0])
        }
        state = try TaskScreen(windows,deadline:deadline)
        gate = state.localGate
        guard !state.partial, ContinuousClock.now < deadline else {throw CancellationError()}
    }

    public func matches(_ trusted:[String],_ apps:[NSRunningApplication]) -> Bool {
        scope == trusted && windows.count == apps.count &&
        captured.duration(to:.now) < .milliseconds(900) &&
        zip(windows,apps).allSatisfy { window,app in
            window.owner.processIdentifier == app.processIdentifier && (try? window.validate()) != nil
        }
    }

    public struct Prepared {
        let text:String
        let snapshot:ContinuousClock.Instant
        let move:NextMove
        public let label:String
    }

    public func prepare(_ text:String) -> Prepared? {
        guard captured.duration(to:.now) < .milliseconds(900),
              case .ready(let candidates) = gate.evaluate(text,final:false),
              let move = candidates.select(), let control = try? state.resolve(move),
              state.uniqueLabel(control.label,verb:control.verb) else {return nil}
        return Prepared(text:text,snapshot:captured,move:move,label:control.label)
    }

}

extension TaskScreen {
    var localGate:LocalActionGate {
        LocalActionGate(controls.enumerated().map {
            TaskGrounding.Item(id:$0.offset+1,verb:$0.element.verb,label:$0.element.label)
        })
    }
}

/// Prepare local labels during recognition. This object never dispatches input.
/// Call cancel on silence, final transcription, cancellation and loss of scope.
@MainActor public final class GlideSpeechPreview {
    public private(set) var preview: SpeechPreview?
    public private(set) var prepared: SpeechPreview.Prepared?
    public var onLabel: (String) -> Void = { _ in }
    private var prefetch: Task<Void,Never>?
    private var selection: Task<Void,Never>?
    private var partial = ""
    private var scope: [String] = []
    private let authorizedApps: () -> [String]

    public init(authorizedApps: @escaping () -> [String]) {
        self.authorizedApps = authorizedApps
    }

    public func begin() {
        cancel()
        scope = authorizedApps()
        guard (1...2).contains(scope.count), AXIsProcessTrusted() else { return }
        prefetch = Task { [weak self, scope] in
            for _ in 0..<6 {
                guard !Task.isCancelled else { return }
                guard self?.authorizedApps() == scope else { self?.cancel(); return }
                guard let shot = try? SpeechPreview(scope:scope) else { break }
                self?.preview = shot
                self?.prepare()
                try? await Task.sleep(for:.milliseconds(450))
            }
            try? await Task.sleep(for:.milliseconds(900))
            if !Task.isCancelled { self?.cancel() }
        }
    }

    public func update(_ words: String) {
        selection?.cancel()
        selection = nil
        partial = words
        prepared = nil
        onLabel("")
        guard !scope.isEmpty, !words.isEmpty, Conversation.socialReply(words) == nil else { return }
        selection = Task { [weak self] in
            try? await Task.sleep(for:.milliseconds(160))
            guard !Task.isCancelled, let self, self.partial == words else { return }
            self.selection = nil
            self.prepare()
        }
    }

    private func prepare() {
        guard selection == nil, !partial.isEmpty, Conversation.socialReply(partial) == nil else { return }
        guard authorizedApps() == scope else { cancel(); return }
        prepared = preview?.prepare(partial)
        onLabel(prepared?.label ?? "")
    }

    public func cancel() {
        prefetch?.cancel()
        selection?.cancel()
        prefetch = nil
        selection = nil
        scope = []
        partial = ""
        prepared = nil
        preview = nil
        onLabel("")
    }
}
