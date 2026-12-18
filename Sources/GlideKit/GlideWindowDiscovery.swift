import AppKit
import ScreenCaptureKit

/// Speculative metadata only. Never captures an image or authorizes input.
/// Start while a provider is responding. A miss should use normal discovery.
@MainActor public final class GlideWindowDiscovery {
    private var generation = UUID()
    private var task:Task<Void,Never>?
    private var candidates:[SCWindow] = []

    public init() {}

    public func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        candidates.removeAll()
    }

    public func prepare(allowedApplications:Set<String>) {
        cancel()
        guard !allowedApplications.isEmpty, CGPreflightScreenCaptureAccess() else {return}
        let current = generation
        task = Task { [weak self] in
            guard !Task.isCancelled,
                  let list = try? await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true),
                  !Task.isCancelled, let self, self.generation == current else {return}
            self.candidates = list.windows.filter { window in
                guard window.isOnScreen, window.windowLayer == 0,
                      let bundle = window.owningApplication?.bundleIdentifier else {return false}
                return allowedApplications.contains(bundle)
            }
        }
    }

    /// Consume at most once, without waiting. The host supplies fresh AX facts.
    /// GlideWindowCapture rechecks the unique window ID before and after new pixels.
    public func take(for app:NSRunningApplication,title:String,bounds:CGRect) -> SCWindow? {
        defer {cancel()}
        guard !app.isTerminated, let bundle = app.bundleIdentifier,
              CGPreflightScreenCaptureAccess() else {return nil}
        let matches = candidates.filter {
            $0.owningApplication?.processID == app.processIdentifier &&
            $0.owningApplication?.bundleIdentifier == bundle && $0.frame == bounds
        }
        guard matches.count == 1, let source = matches.first,
              source.title == title, GlideWindowCapture.isCurrent(source) else {return nil}
        return source
    }
}
