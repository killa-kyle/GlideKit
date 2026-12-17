# GlideKit

A Swift library for connecting a planner to a desktop driver on macOS 15 or later. Requires Swift 6.0 or later. The library uses Foundation and CryptoKit and has no external package dependencies.

## Install

In Xcode, choose File → Add Package Dependencies, paste this repository’s HTTPS clone URL and select the GlideKit library. SwiftPM clients can use the same URL with a version requirement starting at 0.1.0.

## Start a planning turn

```swift
import GlideKit

func begin(goal: String, observation: String) throws -> (GlideEngineSession, GlideEngineSession.Turn) {
    var session = GlideEngineSession(goal: goal)
    let turn = try session.submit(observation: observation)
    return (session, turn)
}
```

Send the turn’s prompt to your planner. Decode a GlideDecision and call `session.admit(_:for:)` with the original turn. Validate the target, authorization and current window before executing. Report the observed result with `session.report(_:for:issued:)`. Set issued when input may have been delivered, even if verification failed. Submit a fresh observation to continue. Stop the session on cancellation or a change in trust.

For a stdio host, implement GlideDriver and call `await GlideServer(driver: driver).serve()` on the main actor. Keep diagnostics off standard output. Use separate sessions and histories for each trust scope.

The host supplies inference, consent, screen observation and input delivery. The package contains no model, login or macOS permission grants. Treat observations as untrusted and review any content before sharing it with a provider.
