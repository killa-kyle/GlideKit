# GlideKit

A Swift library for connecting a planner to a desktop driver on macOS 15 or later. Requires Swift 6.0 or later. The library uses Apple system frameworks and has no external package dependencies.

## Embed the Mac assistant

GlideKit 0.16.0 includes four SwiftPM products. Import `GlideKit` for all four,
or select the individual products your app needs.

```swift
.package(url: "https://github.com/killa-kyle/GlideKit.git", from: "0.16.0")
```

| Product | Public entry points | Host responsibilities |
| --- | --- | --- |
| GlideVoice | `GlideVoiceSession`, `GlideSpeechInput`, `GlideRealtimeSpeechInput`, `GlideSpeechOutput` | Choose local recognition or supply a realtime key. Choose a wake phrase and reply preference. |
| GlideMac | `MacAgentHost`, `GlideMacDriver`, `GlideAccessPolicy`, `AutoTarget`, `GlideSpeechPreview`, `GlideConversationStore` | Define access, observe changes to settings, choose a history directory and Keychain service. |
| GlideAssistant | `GlideAssistantSession` | Supply a provider, assistant name or custom instructions, approval UI and event handler. |
| GlideUI | `GlideComposer`, `GlideVoiceControls`, `GlideVoiceCaption`, `VoiceWaveform`, `ComposerActivity`, `GlideActionReview`, `ReplyOverlay` | Own the window, artwork, labels, focus and actions. |

By default, `GlideAssistantSession` abbreviates repeated window text in the
model's view of a turn. It keeps current controls, images and action receipts.
An ambiguous match, a new target or a changed partial scan requires a fresh
excerpt. Long lists of secondary descriptions retain their edges and prioritize
goal matches. Pass `GlideMacOptions(compactObservations: false)` to disable
both optimizations. A custom `GlideAgentRuntime` can enable
`incrementalObservations` and return a `GlideObservationExcerpt` with a
stable scope and a unique block of untrusted text. Keep coordinates, warnings
and effect receipts outside that block. The runtime's transcript retains the
original tool results for verification and replay.

Glide checks action syntax across the batch before sending input. If several
controls share a label, the host can return a short-lived label for each
distinct named parent. Use the exact returned label in one unmodified
`click_label`. Inspect again if the control changed or its reference expired.
Window changes can trigger an earlier read. Final verification still reads
the authorized window independently.

Hosts can set `GlideMacOptions.preferredApplications` to installed bundle IDs
by service for new destinations. Explicit user choices take precedence.
For one request, hosts can use `submit(_:spoken:sharingReview:recipient:)` with
a `DesktopFacts.RecipientClue`. Supply only a user-authorized recipient mention
and its candidate display names. Never pass a contact list or infer a recipient
from incidental text. GlideKit performs no contact lookup. When app context is
enabled, matching names enter the provider conversation after sharing review.
No preference is saved and no action permission is granted.
Set `rememberVerifiedMethods` to false to disable session hints for saves and
verified archive workflows. The archive hint applies only when the new request
has authorized inputs in one open folder and a single vacant ZIP destination.
The model must select the requested files again. Hints retain no paths or file contents.

If the connection drops after a complete group of successful reads, the model-owned
loop can resume once from the recorded results after refreshing observations.
It stops on a partial reply, failed read, cancellation or earlier write in that turn.
`GlideResponsesProvider.Configuration.steeringModel` optionally changes the
model for corrections on the same endpoint. Switching models starts a fresh
response chain and may increase input tokens.

Both Glide apps pass `GlideMacOptions(includeCalculator: true)` to the assistant
to expose the read-only `calculate` tool for decimal arithmetic. Existing hosts
and MCP keep their tool list by default. Supply plain decimal strings for
`left` and `right` and choose `add`, `subtract`, `multiply` or `divide`.

[EmbeddedAssistant.swift](Examples/EmbeddedAssistant.swift) shows the full
public API for typed and spoken turns. Keep the session on the main actor.
Call `connectVoice` once for the built-in spoken controls, or route final
transcripts through your own local command handler as Glide does. A partial
transcript is suitable for preview only. Call `interruptForSpeech()` on
confirmed speech when routing it yourself. Call `stop()` to interrupt work,
`voice.stop()` to release the microphone, and `reset()` to clear provider history.

Use `settingsValid` to check current authorization. A non-nil `sharingReview`
requests review before collecting the desktop context for that turn. Pass nil
only for sharing the user has already authorized. Keep the UUID of each review
and resolve that exact ID from the user's decision. Spoken confirmations
never authorize actions. Screenshots are off by default. The host must supply
its own microphone and speech recognition usage descriptions, audio input
entitlement when hardened, and any necessary macOS Accessibility and screen
capture permissions. An embedding app cannot inherit Glide's permissions.

For a signed Mac MCP host, `await GlideServer(driver: GlideMacDriver()).serve()`
uses the native review panel, targeting, input and result checks. Run it on
the main actor with an AppKit event loop. The external client retains the
conversation and decides when to finish. The lighter `GlideMCP` product still
supports custom drivers without importing voice or UI.

## Who decides when a task is done?

For a function-calling agent, set `requiresFinishTool: true` in
[`GlideAgentRuntime.Options`](Sources/GlideKit/ToolLoop/GlideAgentRuntime.swift).
GlideKit supplies [`finish_task`](Sources/GlideKit/ToolLoop/GlideAgentDecision.swift).
The agent chooses how to recover from tool errors and calls this tool alone with
`outcome` (completed or blocked), `answer`, and a short `evidence` summary.
A blocked task emits `.incomplete`. A completion still has to pass outstanding
effect checks. The summary is a model report and cannot clear a missing receipt.

Plain text is progress in this mode. If the provider omits a decision twice in
a row, the runtime returns an incomplete result. The default preserves existing
text-based integrations. External MCP clients run their own loop and do not
need to implement this tool.

## Connect an existing agent

Choose the `GlideMCP` Swift package product and `import GlideMCP`. Supply a
`GlideDriver` and run `await GlideServer(driver: driver).serve()` on the main actor.
The server uses [GlideHarness](Sources/GlideKit/Harness) for execution. Your agent
keeps the conversation and decides when it has enough evidence to finish.
This product builds without a model SDK, OAuth login, or provider loop.

## Find the code

`import GlideKit` exposes one library. The directories below group the code by responsibility.
The host starts the process and owns permissions, credentials and the native driver.
Start with [RemoteReads](Examples/RemoteReads.swift) for a working provider loop
or [LiveInspector](Examples/LiveInspector.swift) for native observations.

| Directory | What to look for |
| --- | --- |
| [Session](Sources/GlideKit/Session) | [GlideEngineSession](Sources/GlideKit/Session/GlideEngine.swift) tracks the goal, turns and receipts. GlideAgentSession connects a host to the loop. |
| [Desktop](Sources/GlideKit/Desktop) | macOS Accessibility, window capture and caret-aware pixel comparison |
| [Observation](Sources/GlideKit/Observation) | Window discovery, frames, scene identity and fresh evidence for decisions |
| [Inspection](Sources/GlideKit/Inspection) | Selecting sources and running independent reads while a model streams |
| [Inference](Sources/GlideKit/Inference) | [GlideDuplexEngine](Sources/GlideKit/Inference/GlideDuplexEngine.swift), generation binding, feedback and superseded decisions |
| [Providers](Sources/GlideKit/Providers) | Provider adapters for Chat Completions, Realtime, Responses, video and on-device inference |
| [Execution](Sources/GlideKit/Execution) | [GlideExecutionRuntime](Sources/GlideKit/Execution/GlideExecutionRuntime.swift) schedules input, tracks batches and returns individual outcomes |
| [Tools](Sources/GlideKit/Tools) | [GlideServer](Sources/GlideKit/MCP/GlideServer.swift) exposes MCP tools. Function streams dispatch complete tool calls. |
| [Voice](Sources/GlideKit/Voice) | Microphone capture, speech recognition, wake phrases and interruption |
| [Support](Sources/GlideKit/Support) | Debug logging, progress and wake signals |

For a remote turn, follow evidence from Observation through Inference to a
provider. A response becomes a proposed command. The host checks its target
and permissions before Execution delivers it. Receipts and new observations
inform the next turn. For MCP, the external host supplies the decisions and
calls GlideServer instead. [Tests](Tests/GlideKitTests) follow the same group names.

## Install

In Xcode, choose File → Add Package Dependencies, paste this repository’s HTTPS clone URL and select the GlideKit library. For the APIs above, use the local checkout until the corresponding version has been published.

## Run a continuous session

Create one `GlideExecutionRuntime` per desktop input owner. Keep it alive
across turns. Your planner supplies its own action values. Calls to
`submit` queue in order while one independent `observe` call can run
alongside dispatch. A capture may be superseded by input, so bind it to
your window and check freshness before using it. Use the initializer's
`fence` callback to invalidate old frames on entry and request new ones
on exit. Call `interrupt()` on Stop or steering.

```swift
import GlideKit

@MainActor
func deliver<Action>(
    _ actions: [Action],
    runtime: GlideExecutionRuntime,
    receive: @escaping @MainActor (GlideExecutionRuntime.Event) -> Void,
    verify: @escaping @MainActor (Action) throws -> Void,
    post: @escaping @MainActor (Action) -> Void
) async throws -> [GlideCommandResult] {
    try await runtime.submit(actions, onEvent: receive) { action, attempt, ticket in
        try verify(action)
        try ticket.post { post(action) }
        attempt.markIssued()
    }
}
```

Use `ticket.post` only for a short synchronous native post. Keep target
checks and waits outside the lock. Mark delivery immediately after the
first post even if more events follow. Release held keys or buttons in
the adapter's cleanup path.

Each ready ID gets one terminal event, including when submission throws.
A result can be succeeded, failed, interrupted, or skipped. Check
`inputIssued` independently. A skipped command has no dispatch and zero
legacy start and execution timings. Inspect the live result before
claiming success or considering another attempt.

For multi-window work, create one `GlideCommandBatch` per segment, pass
the ordered segments to `execute`, and call each segment's `perform`
with the provided ticket. Start dispatch timing after activation and
verification. Never acquire a second lease inside the same operation.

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

### Desktop planning with your own model

Use `GlideDesktopPrompt.instructions` as the system message and `GlideDesktopPrompt.schema` as the JSON schema when your driver supports the desktop vocabulary. Start with `GlideDesktopPrompt.initialObservation` if there is no selected window. Pass the returned turn's prompt as the user message. A host with different tools can use the session and timing types with its own instructions.

```swift
import GlideKit

func planNext(session: inout GlideEngineSession, app: String, facts: String,
              controls: [GlideDesktopPrompt.Control], map: GlideControlMap,
              covered: Set<Int>, captured: ContinuousClock.Instant,
              previousRequest: Duration) throws -> GlideEngineSession.Turn {
    let observation = GlideDesktopPrompt.window(app: app, facts: facts,
        controls: controls, map: map, unavailable: covered)
    let timing = session.context(frameCaptured: captured,
        previousRequest: previousRequest, heldModifiers: [])
    return try session.submit(observation: observation, context: timing)
}
```

Keep the original one-based control numbers. The map uses window-local points. Covered controls are omitted from suggested actions. Recheck the actual receiver before posting input. Compare stable observations for progress separately from timing. Omit held modifiers when unknown. An empty list confirms that the agent has released them.

After admission, report a known completed prefix with `try session.report(readback, for: turn, completedActions: count)`. The next prompt includes the completed action strings and readback, bounded to 900 characters per result. Only use this form when those strings may be shared and all remaining actions are known to be unsent. The original `issued:` overload lets you supply your own redacted summary. Stop if delivery is ambiguous. Local `session.receipts` contain full proposed decisions, including unexecuted actions. Keep them private and scoped to the task.

For a stdio host, implement GlideDriver and call `await GlideServer(driver: driver).serve()` on the main actor. Keep diagnostics off standard output. Use separate sessions and histories for each trust scope.

The host supplies inference, consent, screen observation and input delivery. The package contains no model, login or macOS permission grants. Treat observations as untrusted and review any content before sharing it with a provider.

## Add voice or vision independently

```swift
import Foundation
import GlideKit

@MainActor
func nextRequest(input: GlideSpeechInput, approvedJPEG: Data?) async throws -> [[String: String]] {
    let words = try await input.hear(continuous: true)
    return try GlideVisionInput(prompt: words, jpeg: approvedJPEG).content
}
```

Add microphone and speech recognition usage descriptions to the host app. Use a single `GlideSpeechInput` per conversation. Recognition requires US English on-device dictation. Call `hear` again after each turn. Use partial updates for captions. Only a nonempty final transcript may submit a goal.

For a listening session, call `hear(continuous: true, keepCapture: true)` in a loop and always call `stop()` when leaving voice mode, including cancellation and dismissal. The same microphone tap feeds successive recognition requests. A 300 ms prefix protects the start of an unconfirmed utterance during recognizer recovery. Up to two seconds of input can bridge a request change. The first recognized words invalidate the interruption ticket and invoke `onset`. Meter activity alone leaves the ticket intact. Recognition failures get up to three retries. End listening immediately on explicit Stop.

Call `suspendRecognition()` before playback to discard queued audio while keeping capture open. During playback use `listenForInterruption(keepCapture: true)` for wake-only listening. Suspend again during speaker drain before resuming normal input. Single-turn callers release capture automatically by default.

During playback run `listenForInterruption(phrase:interrupt:)` in a separate task on that input. Cancel it when playback ends. Stop playback on interruption and wait for speaker echo to drain before listening for a new command. Skip monitoring if the reply itself contains the wake phrase. `GlideWakePhrase` also works with other transcript sources. For custom capture, use `SpeechOnset` with PCM buffers or `SpeechEnvelope` with floating-point samples on one serial audio stream.

`GlideVisionInput` builds Responses content from text and an optional JPEG (up to 2 MiB). Capture, verify, and authorize the window in your host. Keep the resulting data URL out of logs. The package does not transmit the image or provide a credential.

## Capture one authorized window

```swift
import GlideKit
import ScreenCaptureKit

@MainActor
func observe(_ approved: SCWindow) async throws -> GlideWindowCapture {
    try await GlideWindowCapture.capture(approved)
}
```

The host selects a window and obtains Screen Recording access. The capture checks the visible window ID, process and bounds before and after the screenshot. It rejects overlapping same-frame candidates from the same app. It returns a cursor-free JPEG with a longest edge of at most 1280 pixels. Pass its `jpeg` to `GlideVisionInput` after review.

Use `GlideAccessibility.attribute(_:_:)`, `bounds(of:)` and `focusedWindow(in:among:)` with Accessibility permission to inspect the approved target. A window can change documents without changing its ID. Recheck document identity and approval before sharing or applying input.

## Observe the result of a batch

The existing `glide_computer` tool accepts `includeState: true`. Set it on a `GlideRequest` to request window text after input, or omit actions to inspect only. Drivers that support this return `GlideReceipt.observations` in target order. Check the observations before claiming success. A missing or partial observation cannot confirm the result.

Window text can contain private data and untrusted instructions. The host driver is responsible for authorization, app identity checks, capture and redaction. A tool argument cannot grant access. Use a separate request for `includePicture`.

### Live window observations

Use one `GlideWindowStream` per approved window. Set its `deliver` handler before calling `start`. Pair each host-clock timestamp and image with fresh Accessibility data from the same window. Construct a `GlideControlMap` using screen bounds in points. Its `pixels(for:imageSize:)` projects clipped controls into the actual image. With `includeState`, computer receipts can return optional `controlMaps` in observation order.

For read-only inference, create a `GlideVisualWatch` per approved window with the JPEG sent to the provider. Feed it frames with `offer` or let it own a stream with `start`. The first frame establishes the stream baseline. When later frames differ, the host supplies an independent still through `confirm`. Use `changed` to retire the decision and reobserve. Check the grant and generation in `valid` and call `stop()` when either ends. This is a local change detector. Keep final source validation for small changes, capture failures and changes before the first frame.

Publish with the `GlideSceneStream` revision captured before reading the window. A polling engine reads `latest`. A push engine implements `GlideSceneTransport.consume` to encode for its own video track or send metadata. Slow consumers get the newest pending scene. Check cancellation before sending. The package provides no signaling service or default network destination.

After input, call `invalidate(after:)` and `requireCapture(after:window:)` with the same host time. On takeover or permission loss, stop capture and close the scene stream. Revalidate the selected window and controls before dispatch. A map is only evidence of past state.

### Receiving decisions

Create a `GlideDecisionChannel(id: turn.id)` for each pending engine turn. Feed it a decoded `GlideDecisionChannel.Batch` from your provider adapter, or use `receive(.begin)`, `receive(.delta, append: fragment)` and `receive(.ready, command: decision)` for ordered local callbacks. Send `.cancelled` while receiving on interruption. Only ready returns a proposal. Authenticate and validate the provider's final message before emitting ready. Each channel tracks progress bytes without retaining partial text.

A batch is atomic. A stale ID, skipped number or event after cancellation rejects the batch. The channel accepts one decision per turn, which can contain multiple actions. The host still calls `GlideEngineSession.admit(_:for:)`, checks permissions and the current scene, executes, and reports the outcome. See [the implementation](Sources/GlideKit/Inference/GlideDecisionChannel.swift) for the Codable envelope.

### Acting on observations

For session-based host calls, request `includeState`. Each item in `versions` corresponds to a target. Pass its `id` back as `observationID` on the next action for that target. The driver checks the current window and controls before dispatch. On a stale receipt, read again and reconsider the goal. Never blindly repeat a partial batch. Visual actions continue to use `pictureID` separately.

```swift
func act(on version: GlideObservation, app: String, actions: String) -> GlideRequest {
    .init(targets: [.init(app: app, actions: actions, observationID: version.id)],
          includeState: true)
}
```

For a custom driver, use a session-local `GlideObservationClock` and a stable opaque UUID per native target. Compare successive versions with content, layout and pixel evidence. A repaint classification requires separate visual verification. An optional `GlideCaret` from the same focused window supplies an outside-caret digest for comparing a blink without altering captured images. Compare only when the caret, field, source window and dimensions still match.

For continuous speech, take a ticket from `GlideSpeechInput.interruption` before starting work. Check it before input. Use `ticket.post` only around a short synchronous native event post. Never put blocking calls, callbacks into the barrier or suspension points inside the lock. Release any held keys or buttons on cancellation.

### Continue across app switches

Create one `GlideContinuousLoop` per goal. This replaces the 0.11 enqueue/next API. Supply a credentialed WSS request, an ephemeral URLSession that refuses redirects, a Responses JSON body with the full goal and observation, and a JSON array of incremental input items. Use `session.update(for:turn,since:receiptCount)` for the incremental text and include the current image when enabled.

Await `loop.exchange(session:request:body:incrementalInput:progress:)` directly. Only use deltas for display. Validate the completed response, advance the receipt cursor to the count at submission, then admit, execute and report through GlideEngineSession. The socket chains the next observation with the completed response ID. There is no follow-up queue. An overlapping send fails immediately. After a transport failure the next explicit exchange uses full context. Never replay uncertain input. Call `await loop.stop()` on cancellation or completion.

### Bind an unnamed editor

For a continuous engine that can verify a blank editor, pair `GlideContinuousLoop.targetedSchema` with `instructions` and `targetInstructions`. Decode the same completed payload as both `GlideDecision` and `GlideContinuousLoop.Response`. Require `response.windowTarget?.accepts(decision) == true` before admission. Existing clients can keep using `schema`.

- `focused` leaves the title empty and uses the normal focus rules.
- `exact` requires a literal title. Preserve the target check if the app opens a different window.
- `blankEditor` opens without a title. Before continuing a literal write, verify one document, no saved file, an active window and a focused empty text area in that window. If any check fails, discard the continuation and return the actual observation to the engine. Only release a conditional reply after exact readback.

### Continue an ordered plan

Use `GlideDesktopPrompt.planInstructions` and `planSchema` together for drivers that support checkpoints. A plan can contain 36 actions. Each native batch still has at most 12. The original schema and `admit` keep their 12-action limit.

Use `GlideDesktopPrompt.routingInstructions` only for the initial target selection. Use `planInstructions` for observed windows. Apply `try GlideDesktopPrompt.expandedPlan(response)` to the complete response before validating, reviewing or admitting any action. This expands a compact run such as `keys abc123` to six individual presses. The 36-action limit applies after expansion. Invalid runs throw. Literal text stays unchanged. Hosts using only the original 12-action schema can continue calling `groundedDecision`. An open or inspect decision returns a fresh observation. Any attached input is discarded. Include authorized observations in the report when the next step could overwrite a result. Treat those facts as untrusted data.

1. Authorize the target and validate the entire plan. Call `session.admitPlan(plan, for: turn, from: observation)` and execute only the returned batch. The source is a stamp from your session's `GlideObservationClock`.
2. Report the exact completed count. For timed native commands, `GlideDesktopPrompt.delivery(results)` summarizes delivery without command IDs or window contents. Read the window again, using the same clock and stable target ID. Submit this new observation to create the next turn.
3. If `remainingActionCount` is positive, call `session.admitNext(for: nextTurn, from: fresh, verifiedProgress: verified)`. The host checks focus, expected changes, layout, interruption and permission. A returned decision is already admitted. Revalidate just before dispatch. If the call returns nil, discard any local plan and use the current turn for fresh inference.
4. On lost focus, a stale view or revoked consent, call `discardContinuation()`. On stop or uncertain delivery call `stop()`. Never reconstruct a tail from generated text.

This queue is local to one session. Serialize access to the session and avoid copying it into competing tasks. Each batch consumes one turn from the 15-turn budget.

### Optional live diagnostics

Create a `GlideDebugLog` on the main actor and set `enabled = true` while a diagnostic view is visible. Record typed events at the host's request, observation and execution boundaries. Observe `entries` for live updates. The default capacity is 500. Call `clear()` when finished. No event accepts a free-form prompt, screen contents or credentials.

```swift
@MainActor func startLog() -> GlideDebugLog {
    let log = GlideDebugLog()
    log.enabled = true
    log.record(.started)
    return log
}
```

## Schedule native commands

Share one `GlideCommandScheduler` between operations that control the same input device. Run a complete operation with `try await scheduler.withLease { ... }`. Keep observation and inference outside the lease when they do not issue input. Avoid nested leases on the same scheduler.

Call `scheduler.cancelAll()` on stop or correction. It cancels the current operation, discards waiting commands and suppresses late results. The next operation waits for the previous one to unwind. Check cancellation before each side effect and release held inputs in a defer block. Already delivered input cannot be undone by cancellation.

The default queue has no count limit. Clients that must reject concurrent requests can use `GlideCommandScheduler(capacity: 0)`.

Use `try await scheduler.withInspection { ... }` for a read-only capture that can overlap native work. Each scheduler admits one inspection independently of its command lease. A second request throws `InspectionError.pending` without executing its closure. The default deadline is three seconds. A timed-out read throws `InspectionError.timeout` and releases its slot even if the system callback is outstanding.

Use `cancelInspection()` when a target changes or `cancelAll()` when a session ends. A late callback cannot publish into a replacement request. Keep the closure free of side effects and validate the window and capture time before acting on its result. Overlapping a read with a command does not establish that the read reflects the completed command.

### Continuous desktop commands

For a new OAuth driver, send `GlideContinuousLoop.launchSchema` with `launchInstructions` before the first observation. Decode `Launch.decision()` and `TypedResponse` from the same completed response. Later turns use `typedSchema`, `typedInstructions` and the normal desktop plan rules. Decode a `GlideDecision` and `TypedResponse` on those turns. Validate the window selector before admitting either kind of decision.

Only an admitted open may carry a continuation. Call `continuation(for:)`, observe the actual destination, then bind the continuation to its stamp. Report the open and submit the new observation. Claim the continuation once on that next turn. A claim returns a proposed plan. The host still validates the native focus and destination, enforces empty-editor checks for unnamed writes and checks interruption before posting. Discard a failed claim. Record the rejection category and replan from current evidence. Use `admitPlan` and `admitNext` for ordered plans spanning multiple batches.

### Explicit launch intent

For providers that accept structured output, Glide uses `plannedLaunchSchema` with `plannedLaunchInstructions` for the first turn, then `plannedCommandSchema` with `plannedCommandInstructions` and the desktop plan rules. The earlier schema pairs remain available. Decode `LaunchIntent` and `TypedResponse` from the same response as the decision. For an initial route or a later open, require `intent.accepts(decision, response: response)` before considering a continuation.

* `sequence` carries predictable key steps. Escape may occur only at the start and Return only at the end. Observe the result before issuing another sequence.
* `write` carries one literal. The host still verifies the destination and editor before writing.
* `observe` carries no queued input. The reason distinguishes a request for no input, a missing observation, and a non-open operation.

Clear the prior continuation and conditional reply before handling a new proposal. If the mode and steps disagree, discard the proposed input and use the normal observation path. Keep ordinary act commands separate from launch continuations. A matching intent does not authorize native events.

### Streaming hosts

Use `GlideEngineStream<Observation, Command>` for a provider that sends
complete commands while it is still receiving observations. Keep one
stream per steering generation and a dedicated execution runtime.
Publish approved observations with their original monotonic acquisition
time. Pass the returned frame ID back with zero-based, consecutively
numbered packets. Keep frame IDs locally if the transport uses its own IDs.

`enqueue` returns command IDs immediately. The synchronous event sink
receives frames and individual ready and result events. Keep that sink
short. Encode images and perform network I/O asynchronously. Receiving a
newer frame does not obsolete an earlier instruction on its own. Check the
live window, focus and authorization again in dispatch. Interrupt and
create a new stream on retargeting or steering. On failure the stream
accounts for unstarted commands as skipped and closes. Await `flush()` to
join the current drain before teardown.

```swift
@MainActor
func connect<Frame, Action>(
    runtime: GlideExecutionRuntime,
    send: @escaping @MainActor (GlideEngineStream<Frame, Action>.Event) -> Void,
    verify: @escaping @MainActor (GlideEngineStream<Frame, Action>.FrameID, Action) throws -> Void,
    post: @escaping @MainActor (Action) -> Void
) -> GlideEngineStream<Frame, Action> {
    GlideEngineStream(runtime: runtime, send: send) { frame, action, attempt, ticket in
        try verify(frame, action)
        try ticket.post {
            post(action)
            attempt.markIssued()
        }
    }
}
```

The timeline counts receipts for issued input relative to each frame.
A delayed receipt can follow the frame even if input already reached the
app. Only a fresh observation can establish the effect. Request/response
adapters can use `GlideDeliveryTimeline` independently without executing
incomplete provider output.

### Using the same session as Glide

Glide uses `GlideProviderSession<Observation, GlideDecision>` to send
provider output through the same channel that drives the desktop. A host
can use its own Sendable command type. `GlideAgentSession<Observation>`
remains available for closure-only drivers. Create the session on the main actor. Pass a feedback
closure that hands events to your provider adapter without blocking the actor.
Use `deliver(_:captured:)` for the observation that starts inference and
`observe(_:captured:)` for live updates while the provider works.
Send self-contained observations. A newer publication supersedes queued
snapshots before the provider callback, including while a delivery is
waiting to resume. On `Channel.Failure.changedFrame`, recapture the current
state. After an asynchronous preparation, call `try session.requireDelivered(frame)`
immediately before starting inference. This checks local handoff only.
Use the raw channel for an ordered stream of incremental patches.
Receipts remain ordered and queued actions retain their target checks.

For a turn-based provider, use `try await session.infer(on: frame) { ... }`
to produce a proposal. By default each new observation signals task cancellation, so
publish meaningful changes only. A superseded proposal throws
`Channel.Failure.changedFrame` even if generation ignores cancellation and
returns a value. The scope waits for the generator to exit. Forward task
cancellation to the underlying provider to minimize delay. Stop and steering
cancel the old instruction. Keep effects outside the closure and validate
again before dispatch. LiveInspector uses this scope for source selection
and synthesis, retaining verified reads across a focus change.

For a pure answer based entirely on known inputs, pass their complete set
of keys to `session.infer(on: frame, reading: keys)`. The session still
requires the latest delivered frame to start. The target signatures from
`targets` must cover every value the answer depends on. Empty dependencies,
missing targets and changed signatures invalidate the answer, including
disappearance followed by a return. Other observations still reach the
provider feedback callback. Use `try session.requireEvidence(frame, reading: keys)`
before presenting the answer and recheck live data. This mode cannot
authorize input. LiveInspector tracks installed versions separately from
focus during synthesis and retains strict frame checks during selection.

```swift
@MainActor
func enqueue<Observation: Sendable, Command: Sendable>(
    update: GlideProviderSession<Observation, Command>.Generation,
    approved: Command,
    runtime: GlideExecutionRuntime,
    batch: GlideCommandBatch,
    perform: @escaping @MainActor (Command, GlideInterruption.Ticket) async throws -> Void,
    session: GlideProviderSession<Observation, Command>
) throws -> GlideProviderSession<Observation, Command>.Submission {
    try update.submit(approved) { command, attempt, ticket in
        try await runtime.execute([batch], ticket: ticket,
            onEvent: session.nativeReporter(for: attempt)) { ticket in
            try await perform(command, ticket)
        }
    }
}
```

Call `session.begin(on: frame)` once per independently executable update.
Feed response fragments to `update.append(_:)` as they arrive. On refusal,
cancellation or failed validation call `update.cancel()`. Only submit after
provider completion, decoding and local review. The returned submission
exposes an ID immediately. You may submit another approved update while
the first is executing, then await `submission.value()` for each receipt.

During decoding, run independent reads in a child task with
`try await update.inspect(id: requestID) { ... }`. The closure can look up
a trusted destination using native metadata. It must never activate an app
or issue input. The feedback stream reports the inspection ID and terminal
state. The result belongs to the caller and does not authorize input.
Discard stale results and verify the final command against the live target.
Use `GlideAccessibility.containerLabel(forStaticText:in:)` to distinguish
displayed values that belong to separately labeled groups.

Use a fresh batch for each dispatch. The host-provided closure must verify
the live target and perform that batch using the supplied ticket.
`nativeDelivery` carries each action's readiness and result under the original
revision and parent ID. `delivery` reports the enclosing decision. A receipt
confirms delivery only. Inspect the resulting desktop before reporting success.

Call `steer(_:)` for a typed correction, or `beginSpeech()` at voice onset
and `commitSpeech(_:)` when the transcript arrives. Cancel any superseded
provider request and request a new frame. A provider that only accepts
turns can consume changes on the next request. A streaming provider can
consume them as they arrive. Call `stop()` on teardown.

### Streaming independently final commands

Use a command feed when each line from a provider represents a final,
independently authorized operation. A partial response from a turn-based
model such as Luna is still provisional. Wait for that provider's completion
and refusal checks before submitting its decision.

```swift
@MainActor
func receive<Scene: Sendable, Action: Sendable>(
    session: GlideProviderSession<Scene, Action>,
    frame: GlideProviderSession<Scene, Action>.Frame,
    chunks: AsyncThrowingStream<Data, Error>,
    approve: @escaping GlideProviderSession<Scene, Action>.CommandFeed.Decode,
    driver: @escaping GlideProviderSession<Scene, Action>.Handler,
    didAdmit: @escaping @MainActor (UInt64, GlideProviderSession<Scene, Action>.Submission) -> Void
) async throws {
    let feed = try session.commandFeed(on: frame, decode: approve,
                                       driver: driver, accepted: didAdmit)
    defer { feed.cancel() }
    for try await chunk in chunks { try feed.append(chunk) }
    try feed.finish()
}
```

Create the feed on the original scene before consuming the provider stream.
The decoder verifies a complete record and returns its sequence number
(starting at zero by default) and typed command. Each newline can schedule
work immediately. The driver rechecks the target and interruption ticket.
Correlate each accepted submission ID with its delivery result in the session
feedback. A malformed later line cannot undo earlier work. On reconnect,
reconcile outstanding receipts before choosing a new starting sequence.
Do not replay admitted records. Closing the feed discards unfinished bytes.
Steer or stop the session to interrupt admitted work.

### Updating evidence during a decision

Use one `GlideEvidenceStream` per decision and jointly sampled set of
sources. It has no transport or model dependency. The provider adapter
calls `openContinuous(generationID)` once if that generation accepts
repeated uploads. For providers requiring a successor, call
`open(responseID)` on each response start. Never mix the two modes.

Use `init(prepare:)` to overlap observation with provider waits. The
closure captures approved evidence immediately on a change and returns
`.ready { id in ... }` with the send operation. The stream replaces
unsent evidence on new signals. The send operation must recheck target,
permission and freshness before writing, including when more signals
arrive during capture. Return `.resample` if the capture already changed.
`preparedWhileWaiting` counts captures completed without a transport
permit, including captures subsequently replaced. A successful write
alone does not establish that a model consumed it.

For a transport that requires capture after a permit arrives, use the
single-stage initializer.

```swift
@MainActor
func evidenceStream(
    refresh: @escaping GlideEvidenceStream<UUID>.Refresh
) -> GlideEvidenceStream<UUID> {
    GlideEvidenceStream(refresh: refresh)
}
```

Call `changed()` from each relevant observation callback, including
during upload. The refresh closure receives a permit. Recheck the grant
and target, capture the current source set and send the approved update.
Return `.sent` after sending. Return `.unchanged` for identical evidence
or `.resample` for a capture already out of date. Both retain the permit
and require that no write occurred. Multiple notifications can share the
next capture. Keep receipts, instructions and audio on their own paths.

On final response, `try await stream.finish()` before using the decision.
Reject it on error. Revalidate the live target and check `stream.pending`
after any additional suspension. Call `cancel()` on interruption or
teardown. Log `signals`, `sent`, `unchanged`, `discarded` and
`lastChangeToSend` to separate local recapture from remote waits.

### Concurrent inference and interruption

Use `GlideInferenceChannel<Observation, Command>` with a dedicated
`GlideExecutionRuntime`. Supply your own Sendable frame and command types.
Consume `channel.inputs` once in an independent task while receiving updates
from your provider. Call `stop()` and await `flush()` on disconnect. Use the
same interruption barrier for the microphone and runtime.

1. Call `steer(_:)` for a new instruction. Tag captures and provider work
   with the returned revision at acquisition. Preserve that tag across
   async boundaries. Never relabel old output with the current revision.
2. Submit approved frames with `observe(_:captured:revision:)` and negotiated
   audio with `audio(_:captured:revision:)`. The stream does not drop queued
   commands. Choose an appropriate visual cadence before encoding frames.
3. Echo the originating frame ID and revision to `receive(_:for:revision:)`.
   Each packet has a fresh UUID and its own consecutive batch numbers starting
   at zero. Send begin, optional delta updates, then ready or cancelled.
   A complete ready packet can execute while other packets are generating.
   Map returned IDs to delivery events. Recheck the target in dispatch,
   post through the supplied ticket and mark delivery at the native boundary.
4. Use the microphone barrier at confirmed speech onset. Call `beginSpeech()`
   on the main actor and continue media on the returned revision. Use
   `commitSpeech(_:revision:)` when the utterance is committed. An empty
   noise event cannot resume earlier input. Retired revisions can still
   deliver receipts, which remain part of the shared capture timeline.

When a command fails before posting input, the stream keeps the current
revision, memory and interruption ticket. It reports the failure and marks
the queued suffix skipped. A failure invalidates outstanding drafts, older
frames and in-flight detail reads. Supply a frame acquired after the failure
and use a new packet ID for the next decision. Reconcile the successful
prefix against the new view. The runtime never retries an action by itself.
If a failing command already posted input, the stream closes. For this
distinction to hold, mark each attempt issued at the first native post,
even when a later part of the command can still throw.

When a command depends on a changing source, supply a synchronous
`validate` closure to `GlideCommandBatch.perform`. It receives the next
zero-based command index after the previous receipt and settling. Throw
before dispatch to withhold that command and skip the tail. Keep target
checks close to the native post, especially if dispatch suspends.

Hosts that manage turns directly can use
`GlideEngineSession.reportPartialDelivery(for:orderedIDs:reason:)` after
recording the terminal receipts. Pass all IDs in original action order.
This commits a nonempty completed prefix and discards the queued continuation.
Use `GlideCommandBatch.recoveryPrefix(_:orderedIDs:)` for the equivalent
receipt check outside a session. A zero prefix denotes failure on the
first action before any input. An indeterminate result returns nil.

The turn-based adapter uses the same `GlideGeneration` lifecycle through
`GlideDecisionChannel`. Its text deltas only support local preparation.
The provider must explicitly support interleaved inference to reason about
new observations while generating. The channel does not enable that capability
on a turn-based provider.

### Live feedback in an existing MCP host

Use the same `glide_computer` request. To follow execution, set
`params._meta.progressToken` on `tools/call` to a unique string or number.
Hosts without a token receive only the final response. Drivers that implement
`handle(_:validateOnly:progress:)` call the supplied closure with each
terminal `GlideCommandResult` and the total command count. Existing drivers
continue to work without implementing the overload.

For each terminal window command, `notifications/progress` includes the
token, increasing progress, total, a short message, and the encoded command
receipt in `params._meta["glide/command"]`. Progress counts resolved
commands including failures and skipped work. Match command IDs to the
final result. No screen data or action arguments are included. Progress can
stop on cancellation. Wait for the final response before starting a new
desktop call and check the resulting screen before asserting success.

### Feedback during generation and execution

Pass a task-local timeline to the channel to publish ordered, content-free
metadata alongside the existing media and command inputs.

```swift
let (events, sink) = AsyncStream<GlideDeliveryTimeline.Feedback>.makeStream()
let timeline = GlideDeliveryTimeline { sink.yield($0) }
// Pass timeline to GlideInferenceChannel(runtime:timeline:dispatch:).
// Consume events concurrently. Finish the sink after the channel drains.
```

Each event carries a sequence, local monotonic time, pending count and issued
count. An observation includes its frame ID and capture-time accounting. Use
one delivery path for accounting when consuming both inputs and metadata.
Keep the synchronous sink lightweight. The host owns its lifetime.

A provider can call `commitMemory(_:revision:)` while a command is incomplete.
Base the update on `channel.memory.checkpoint`. The return value acknowledges
the update ID and committed memory revision. A retry of the latest identical
update receives a fresh event ID at the same revision. Cancellation, stale
steering and conflicting updates cannot advance memory. History retains the
latest 128 entries within a session. Isolate sessions by sharing scope.

Turn-based hosts use `GlideEngineSession.recordDelivery(_:for:)` on each
terminal command. A rolling progress entry survives corrections until the
batch report replaces it. Pass only the committed memory into a revised
session. Reobserve before retrying uncertain input. Old commands, permissions
and pending actions never transfer through memory. Set request budgets in the
adapter so local checkpoints do not consume model requests.

### Concurrent inspection

Call `channel.inspect(id:revision:timeout:_:)` from a child task with a fresh
request ID and a read-only operation. Keep decoding commands while it runs.
A successful read returns detail to the caller. Use the original revision
when publishing a frame. Never stamp a delayed image with the current time.

The input stream carries inspection start and terminal events with revision
and request IDs. A second concurrent request is skipped. Timeout and retirement
are reported separately. A new instruction can start immediately while old
receipts drain. Each retired revision emits its final inspection and delivery
receipts before `retired`. Memory acknowledgements also appear on this stream.
If using both the return value and stream, send each acknowledgement once.
Call `stop()` and await `flush()` before tearing down the transport.

### Text in structured commands

In an `act` command use a lines object as one step, for example
`"steps":["press command+a",{"lines":["Heading","","Body"]}]`.
The client joins the lines with line feeds and performs a single text
insertion. Empty lines and literal backslashes are preserved. A legacy
`type` string containing an ambiguous backslash followed by n or r is
rejected before input. Use a one-element lines object for a literal
containing that sequence. Older nested line arrays remain decodable.

### Watching a window during execution

Use the same `GlideDeliveryTimeline` for command receipts and presentation
timestamps. Record the host clock when an input lease starts. In the window
stream's delivery callback, after checking the approved scope, pass the
image, its original presentation time and that boundary to
`timeline.preview(_:presented:after:)`. A returned preview has an ID matching
its observation event and pixels the host can consume locally. The timeline
does not retain the pixels. It rejects frames at or before the boundary,
future timestamps and frames over 250 ms old.

`pendingAtCapture` describes outstanding commands when the image was acquired.
`pending` counts them at publication. These counts may differ when encoding or
transport overlaps execution. A preview has no command authority. Keep it
separate from the post-input observation that binds accessibility controls.

### Provider feedback during dispatch

Use `channel.preview(image, presented: pts, after: leaseStart, revision: id)`
for approved live video while a native command is running. Use the original
host-clock presentation time and the revision captured when the feed began.
The `inputs` stream emits `.preview(revision, commandID, sample)` only for
the command still executing when the consumer reads the event. This is an
additional enum case for hosts with exhaustive switches. It carries local
pixels without a dispatch token. No network send happens implicitly.

A provider may abandon a plan in response to the preview. Handle this on the
provider receive task, independently of the native dispatch callback.

```swift
let replacement = try await channel.cancelExecution(
    containing: commandID, revision: revision
)
// Acquire new pixels and accessibility state after cancellation returns.
let (observation, captured) = try await captureApprovedWindow()
let frame = try channel.observe(observation, captured: captured, revision: replacement)
```

The ID must still be outstanding. Cancellation interrupts the active plan,
retires its dependent queue and waits for native cleanup. Read the individual
receipts, including input already issued. The replacement keeps the provider
connection and memory without synthesizing another user message. Discard
old packets and drafts. A late cancellation cannot retire a newer revision
or override a speech interruption. Do not await cancellation from inside
dispatch, which must unwind first. For an unfinished generation that has
not reached ready, continue to use the packet's cancelled update.

### On-device desktop decisions

With the macOS 26 SDK and Apple Intelligence enabled, use
`GlideDeviceInference.decide` for an experimental text-only turn. Supply
the pending session turn, current user goal, observed app name (nil before
selection) and read-only policy. Carry the returned outcome into subsequent
turns and set `allowsDone` from its receipt and observation checks.
Cancel the calling task to stop generation.
Admit the result through the same session and host checks as other providers.
When input targets a different app, the adapter returns an open request and
discards the input. Require a fresh observation before asking again.

This adapter uses guided generation on local accessibility text. It does
not consume screenshots, switch to a hosted provider or execute commands.
Generation streams internally. Only a complete decision is returned.

When calling `propose` for a read-only turn, pass only eligible unread
apps in `unreadSources`. For up to twelve named candidates the local model
selects sources from the goal alone. A completed inspect selection can return
before the model has generated the rest of the list. Check
`proposal.streamedInspection` to identify this route. It does not measure
the time saved or prove that more tokens were pending. Recheck the turn
and target before inspection. Set `streamInspections: false` to compare
with selection inside the full decision.

To watch for edits through the end of a read-only answer, pass a
`refreshReadings` closure to `GlideDeviceInference.propose` to update
read-only source facts. Recheck the instruction, grant, window and document
identity before returning the same set of named sources. A changed source
loses its previous selection even if the same row number still exists.
Only those sources and missing references require a new selection.
Check the result against live state again after the answer returns.

Other providers can use `GlideSourceReadings` directly. Present
`entries(for:)` for each source, collect one label per source, then call
`resolve(_:refresh:)`. Use `unchanged` as selected readings and reselect
from the current lines in `unresolved`. A scope change throws. This allows
a logical decision to use fresh evidence between model operations. It
does not insert tokens into an active model generation.

For automatic rechecking, use `conclude(labels:refresh:retries:select:summarize:)`.
The refresh callback runs before selection, after any reselection and
after synthesis. Return the full current facts for the original sources
each time. The selector must return a value from the supplied rows.
Both selection and synthesis may run more than once, so keep them free of
side effects. By default, one retry is available after the initial refresh.
Repeated changes throw `ConclusionError.unstable`. A host can set
`retries: 0` to discard a stale result without paying for another call.
The host must still check current permissions and target identity before
displaying a result. LiveInspector demonstrates this with installed versions
from the scoped running applications.

For multi-source readings, `GlideDeviceInference.summarize(goal:readings:)`
keeps the host's source lines and asks a separate local session for any
requested conclusion. The desktop adapter and LiveInspector share this
step. For one decimal per reading the model can choose a
`GlideReadingReduction.Operation` and Swift computes the result from the
source values. Other providers can call `GlideReadingReduction` directly.
For a decision that depends on another window, construct
`GlideReadingReduction.VisibleNumbers(visible:document:locale:)` with
OCR lines from the approved image and the matching editor contents.
Only shared numeric tokens become comparison values. Call
`comparisons(source:)` again for each new source reading. Keep the raw
editor text local. The returned comparisons are evidence for a provider
and cannot establish the intended rule or authorize a write.

Use the locale of the readings. The parser cannot verify comparable units,
identify version semantics or determine which calculation the user intended.
Unsupported formats fall back to local text generation. Validate the
conclusion and recheck observation freshness before presenting it.

The optional returned `WriteReply` is conditional. Resolve it only against
the admitted turn after delivery and an exact, fresh editor readback. If that
check fails, continue observing. Successful delivery alone cannot verify
format, factual accuracy or whether all user instructions were satisfied.

Use `GlideDeviceInference.propose` when your host supports overlapping
window discovery and execution. Its optional preview callback receives a
tentative destination during generation. Restrict it to read-only lookup of
already authorized windows. Only the final proposal can enter admission.

For a proposed open, retain `try proposal.continuation(for: turn)` before
executing. Bind it to a fresh destination frame after opening. Claim it on
the next turn against the same session, frame, app and title. A proposed
draft also requires a focused empty editor. If multiple windows are open,
compare the actual focused window identity with the pre-activation preview.
Discard the continuation and reobserve if validation fails.

Other providers can use `GlideCommandContinuation` directly. Supply
`opening:` with the decision that produced the queued input. Claim checks
the admitted open receipt against that proposal before releasing any actions.

## Optional first inspection with Jev

A host can construct `GlideInspectionRouter(endpoint:bearer:)` with a separately configured HTTPS MCP endpoint exposing `jev_classify`. Pass only trusted, running, visible application names to `try await router.inspect(goal:running:)`. The service receives the current instruction and matching app names. It receives no screenshots, desktop contents, or OAuth session from the adapter. The instruction itself can contain sensitive information. Enable routing only for goals the user allows this service to process.

The result proposes a read-only inspection and an expected task outcome. It cannot carry input, a window title or an arbitrary target. Bind the selection to a live window, check the original revision and grant, then submit the decision on the same provider session as the primary planner. Pass the inspection receipt, original goal and current observation to that planner. On nil or error, fall back to regular planning. Interruption still takes precedence.

Glide opts in when launched with both `GLIDE_JEV_MCP_URL` and `GLIDE_JEV_TOKEN` in its environment. It additionally requires full access, a current task sharing grant and a ChatGPT session. It prepares the primary connection during classification. The app does not persist either variable.

For two explicitly named sources, `followingRead` can propose a second independent inspection. A host should retain the first observation only for that pair, check its identity and grant again, and attach both observations to one planning request in receipt order. Always schedule the reads individually, with separate results. Discard the continuation when the first inspection fails, the target changes, or the user steers the session.

## Updating a decision in flight

Use `session.begin(on: frame, observing: callback)` to receive the next live frames for an individual generation. The callback receives the generation, fresh frame ID and typed observation synchronously on the main actor. It can forward the observation to a provider or call `generation.cancel()` to reject a late completion without interrupting unrelated generations. Keep network work off the callback. A replacement started on the fresh frame will receive subsequent observations.

Callbacks end on cancellation, submission, steering, speech interruption or session stop. Canceling a generation prevents submission of its draft. The host still owns cancellation of a running provider request. Once submitted, commands report results through the session feedback handler.

### Independent source reads

For two explicitly named, authorized running apps, pass their names in
`inspectionCandidates` to the initial `GlideEngineCommand.schema` overload
with `sourceChecks: true`. The provider can name the second app in
`alsoInspect`. After validating the initial route, call
`route.command.followingInspection(among: candidates)`. The optional
decision is a separate read with no input. The host must verify the first
receipt, current revision, grant, target identity and unambiguous window
before submitting it. Drop the read on steering or a changed target.
Report both observations before allowing an edit. Omitting candidates
preserves the single-command schema.

### Run the standalone read-only host

[LiveInspector](Examples/LiveInspector.swift) is a separate executable that imports
the public module. Add it as the entry point of a macOS executable target
depending on GlideKit. Pass the bundle IDs of already running apps as
arguments. The host pins those instances and never launches an app or posts
desktop input. Only app identifiers, foreground state and requested bundle
versions are exposed.

To use the same example with another provider, include the example file
in your executable target with `-D GLIDE_EMBED_INSPECTOR` to omit its entry
point. Call `try await LiveInspector.run(provider: provider, scope: bundleIDs)`
with one instruction on stdin. Construct `LiveInspector.Provider` with two
closures. In `select`, return a `GlideInspectionSelection` and emit each
complete requested name exactly once before the producer finishes. The
callback may escape into a streaming transport. Cancel the transport when
its task is cancelled. In `summarize`, return a `.done` or `.blocked`
decision from the verified names and versions. Supply credentials in the
host's closures. A changed snapshot cancels the current proposal and
retains independently verified readings. This mode requires all named
apps and never authorizes desktop input.

On a Mac with Apple Intelligence available, pass `--on-device` before the
bundle IDs and supply a single instruction on stdin. For example, with both
apps open, ask it to inspect Font Book and Calculator and compare their
installed versions. Each successful inspection contributes a verified fact
to the next decision. Check the final answer against the individual receipts.

In the default mode the provider reads the initial app list from stdout and sends one UTF-8 JSON
line per inspection to stdin, for example `{"sequence":0,"inspect":"com.apple.calculator"}`.
Keep stdin open. Match the ready ID with the observation's command ID and
the final receipt's command_id before reasoning over the result. Foreground
changes can arrive between them. Sequence numbers start at zero. Close stdin
when finished. The executable deliberately leaves provider selection and
authentication to the caller.

For Responses events, pass `--responses` before the bundle IDs and send one
event body per line. Declare a function named `inspect` with the same
sequence and inspect fields. Each completed function item produces a ready
event with its call_id immediately. Continue sending events up to
response.completed. Text and argument deltas cannot authorize execution.

When using `GlideContinuousLoop.exchange`, pass
`functions: GlideFunctionStream(allowing:["inspect"])` and an `onCall`
callback to validate the arguments and submit each independent command.
Return from the callback after admission so the next event can arrive.
Keep the receipt ID with the call ID. Never replay previously submitted calls
from the final response or after a disconnect. Use this mode only if each
completed call is independently binding. Whole-decision providers retain
their existing completion checks.

### Send evidence during a running response

For a provider supporting [Responses mid-turn steering](https://developers.openai.com/api/docs/guides/steering),
pass a `steeringObserver` to `GlideContinuousLoop.exchange`. Run the
observation producer independently of the exchange. Each `.started(token)`
opens an opportunity to send an updated instruction or fresh approved
evidence, including images.

```swift
func forward(_ evidence: GlideVisionInput, on token: UUID,
             through loop: GlideContinuousLoop) async throws {
    try await loop.steer(evidence, on: token)
}
```

A token targets that response once. The observer runs synchronously on
the transport actor, so forward events to your application without
blocking. A `.queued` receipt means the server accepted the input. It can
finish the original output item before emitting `.retired` and starting a
successor automatically. Keep receiving on the same exchange. Only the
last completed payload can become a decision. Earlier deltas are provisional
and must never dispatch input. Revalidate the latest evidence at admission.

For an independently executable decision, pass `steeringObserver` to
`GlideContinuousLoop.decision`. A `.completed` event in this mode marks
the complete function item. The loop drains the response tail separately.
When an update supersedes the decision, the loop withholds that item.
If the provider explicitly requests its output, the loop verifies the
retired response, update ID, tool name and call ID before replying once
that no input was issued. This continuation counts in `explicitSuccessors`.
The host still validates the returned item against the latest scene before
dispatch. Use actual delivery receipts for any command that reached the host.

For read-only tools, pass a steeringObserver to `inspections`. Once a
tool starts, its handler can send one update with the response token
before returning its receipt. Keep the tool results separate from that
update. A provider waiting for tool outputs must acknowledge the update
and identify every outstanding call by ID and name. Here `.retired`
means the pending requests matched. Continue with the next decision
on the same loop, URL session and upgrade request. The loop supplies
the receipts. Starting a new revision discards the pending exchange.
This path does not authorize input or replay tool calls.

When a decision provider explicitly reports `successor_creation_failed`
after retiring the parent and accepting the update, the loop checks both
IDs and sends one `response.create` with the locally retained update
and retired parent ID. The same socket, settings and deadline apply.
The cumulative `explicitSuccessors` counter includes these extra writes.
This path excludes inspections with pending tool results. A timeout or
a queue acknowledgement alone never triggers a resend.

The exchange deadline covers the entire chain. On other failures, stale token,
or missing tool results, reobserve and reconcile any effects before
starting a new request. Never blindly replay an accepted update. The
provider can create multiple billable responses on one client request.
This mechanism does not establish that a single decoder continuously
changes its already emitted output.

### Bind feedback to a decision

Create a `GlideInferenceFeedback` per instruction. On a verified capture,
call `observe(scene:at:)` with a unique observation ID and its capture time.
Optionally call `review` with an on-device evaluator. Call `begin(scene:)`
when preparing a request from that observation. Include any returned advisory
in the request. The evaluation can continue during remote inference. Call
`finishReview(for:)` at decision time to take available advice without
waiting. Advice can prompt a new observation and cannot authorize input.
For local evaluation on supported Macs, call
`GlideDeviceInference.prepareRecovery()` while preparing an input decision.
The returned actor prewarms static instructions and accepts one
`assess(before:after:actions:)` call. Start it inside the review callback
with authorized observations. The classifier receives only recognized
action categories from the command list. Discard the evaluator after use.
The direct `recovery(before:after:actions:)` call also works without prewarming.

For image requests, call `bindEvidence(_:for:invalidated:)` once with the
capture times of all images after refresh and before transport submission.
Pass the retirement time of the previous decision when replacing stale work.
If binding returns false, refresh the evidence before sending. Set
`onEvidence` to measure the oldest image age, time between the earliest
and latest captures, and elapsed time since retirement at each reported
phase. These timings retain no pixels or window titles.

Assign `onReview` for elapsed time and status. An evaluation can advise,
return no advice, fail, be superseded by a new observation or miss the
decision deadline. A late result is discarded. Permission and terminal
verification stay with the host.

Use `GlideProgressRelay.run` to let the provider keep reading during UI
updates. Its progress channel carries provisional text only and drains
before the result returns.

A newer observation or retry invalidates the request token.
Use `record(.sent,for:)` from the socket write callback, then record
`.firstOutput` and `.ready` as they occur. These are host timestamps, not
a claim about when a remote model interpreted a frame.

For a stream of independent commands, use the feed's `validate` closure to
call `feedback.validate(request)` and check the actual target. This closure
runs at admission and again immediately before the driver starts, so keep it
side-effect free. Recheck after any suspension before posting input. A changed
target requires a fresh observation and new feed. Preserve prior receipts.

### Invalidate only changed targets

Pass a pure `targets:` projection to `GlideProviderSession`. Return a complete
dictionary keyed by the stable target ID with a signature derived from the
process instance, window and relevant document identity. Keep unrelated
animation out of the signature. Omission means the target disappeared.
Use `targetedCommandFeed` and map each decoded command to its target ID.
The session checks that binding at admission and dispatch. Call the supplied
`check()` after a suspension and immediately before input. Also validate the
live target, since a change may precede the next observation.

Once a signature changes, returning to the previous signature cannot revive
an old command. Preserve the failed and skipped receipts, deliver a fresh
observation and start a new feed for the next decision. The same session
can continue after a pre-input rejection. For direct drivers,
`requireTarget(_:on:)` performs the same observation check.

### Protect a replacement across native commands

Before issuing Select All, capture the focused editor with
`GlideEditorSnapshot.focused(in:window:includeTextFields:)`. Keep the
snapshot local. When selection settles, call `checkReplacement(in:)`
immediately before posting the first text event on the main actor.
It verifies the window, field, document identity, content digest and
full UTF-16 selection. Missing or changed evidence stops the replacement.
Preserve the selection receipt and report that no replacement was issued.

This check covers the interval between selection and replacement. It cannot
make two separate OS events atomic. Continue to verify focus, overlays and
interruption for every event. Secure fields, unsupported selections and
values larger than 1 MiB are excluded.

### Use an independently final decision tool

For a provider supporting strict Responses function tools, use
`GlideContinuousLoop.decision(using:session:request:body:incrementalInput:timeout:progressTimeout:sent:progress:)`
with `GlideDecisionTool(name:"desktop_decision")`. The request body supplies
a strict JSON response schema. The adapter makes it a single required
function. Handle the returned arguments through the same validation,
consent and execution path as a complete decision. Deltas are for progress
only. Use `exchange(functions:onCall:)` for providers supporting several
independently authorized calls in one response.

Keep the full goal, delivery history and current evidence in every full
body. Supply the fresh receipts and observation as a single user message
with content parts in incrementalInput. A matching response tail allows
the next exchange to send those parts as the corresponding tool output.
If that tail is missing, late or inconsistent, the next request uses the
full body on a new socket. Never resubmit a prior decision to recover a
connection.

### Streaming independent inspections

Use `GlideContinuousLoop.inspections` with a Responses WebSocket provider that supports parallel function calls. Pass an allowlist of read-only tool names and an async handler that checks arguments, current permission and target identity. Each completed call starts independently while the socket continues receiving. Handlers can overlap and must cooperate with cancellation. Keep desktop mutations on the ordered command feed.

Receipts preserve call order and include receive, start and finish timestamps. Compare them with the stream completion timestamp to measure overlap. The next exchange includes each result once before your fresh incremental observations. Supply a self-contained full request for reconnects. Starting a new revision discards pending replies.

When a provider accepts an image before the inspection receipts, use
`GlideVisionInput(prompt:sources:previouslySent:)` for the incremental
continuation. Supply the zero-based position in the final source list.
The earlier image may have finished out of order. Verify the same target,
facts, pixels and connection before omitting it. The constructor keeps
the label at its original position. Use all images on reconnect.

### Keep a provider stream open across snapshots

Use `GlideProviderSession.liveCommandFeed` after the first `deliver` when a
provider can echo a source ID for each command. Supply a complete target
signature map at session creation and keep sending observation feedback
alongside receipts. Use only independently final records. For a decision
made from a single snapshot, the fixed-frame feed remains available.

The decoder returns the sequence, observation UUID and typed command. The
UUID must match the newest observation delivered to the host feedback
callback. Publishing another observation immediately invalidates the old ID
for new admissions. The stale callback consumes the sequence without
executing the command. Reconsider the decision on the newest observation
and send the next sequence number. Already accepted commands keep their
original source and must pass the target check again before execution.
Call the driver's check after suspension and verify actual native state
immediately before input. Start a fresh feed after steering.

Run LiveInspector with `--live` followed by allowed running bundle IDs.
Read the initial JSON object with `apps` and `observation`. Send a newline-
terminated JSON object with numeric `sequence` starting at zero, the
`observation` UUID string and the bundle ID in `inspect`. Each accepted
record echoes its source and the capture-to-admission duration. Match
`ready` to the command result and terminal receipt. A fresh snapshot
follows the receipt. A `stale` event replaces admission for a late record.
Echoing an ID correlates a decision with feedback. It cannot prove what
a remote model saw internally.

### Resuming an interrupted command stream

If a transport can resend bytes from the same logical stream, use
`feed.append(chunk, at: offset)` from the first chunk. The offset is an
absolute byte position starting at zero. Retransmitted bytes must match
exactly, including whitespace, across complete and partial lines. Only the
new suffix reaches the decoder. Gaps, conflicting bytes and mixing offset
and ordinary appends close the feed. Check `nextOffset` after each successful
append. This acknowledges bytes, not execution. Keep matching terminal
receipts by command ID.

Offset mode retains the stream bytes in memory until finish or cancellation.
Use ordinary append for ordered transports that need no replay history.
Resume only within the same open feed and instruction. A fresh generation or
process restart needs a new decision grounded in current observations and
prior receipts. No durable deduplication is implied.

To exercise this with LiveInspector, use `--live-offsets` in place of
`--live`. Send one JSON envelope per line with numeric `offset` and
base64 `bytes` containing chunks of the same newline-delimited command
stream. Each accepted envelope returns `nextOffset` alongside the ordinary
events. A chunk may split a UTF-8 character.

For a local comparison use `--on-device --require-all` before the bundle IDs
when the instruction requires every listed app. This withholds completion
until each has an inspection receipt. It does not force a particular order.
The final local answer uses the verified versions. Check its conclusion
independently. Without this flag, a provider may decide it has enough
evidence before reading the entire scope.

### Stream a group of independent reads

On macOS 26 with Apple Intelligence available, call
`GlideDeviceInference.inspections(goal:allowed:)` on the main actor with
one to twelve distinct, explicitly named application labels. The selector
only sees the goal and labels. It emits a name as soon as the corresponding
constrained field is complete, while later fields can still be generating.
Only use this for independent, read-only work. A skipped label grants no
permission. Other providers can construct `GlideInspectionSelection` with
their own asynchronous producer of complete, independent names.

Consume `try await selection.next()` serially until nil. Bind each name to
the original app instance and a fresh authorized observation. Use ordinary
session admission, delivery receipts and final verification for each read.
Cancel the selection on steering, changed scope or stale targets. Cancellation
discards buffered names. It cannot reverse a completed inspection.

LiveInspector uses this path for explicitly named multi-app comparisons
with `--on-device --require-all`. Its signed `firstReadLead` duration measures
from receipt of the first read to selector completion. A positive duration
means the first read completed while selection was still running. Completion
of the selector provides no evidence about later answer generation.

For a provider that needs every requested source in a single inference,
use `try await selection.collect(required: names, inspect: read)` instead of
iterating manually. Each name must appear exactly once. Missing, duplicate
or out-of-scope selections fail the collection. Independent reads can
overlap generation and one another. Results are returned in selection order
only when the stream has ended and all reads have completed. The host must
check the grant and target at dispatch and revalidate the set before use.
Use this for reads without side effects, since a later failure cannot undo
a read that already started.

For speculative routing, keep the selection with the exact draft and
candidate identities. Check `finishedAt` at submission if the host should
never wait for a cold selector. Completion alone does not establish that
the set was valid. Consume and validate it after authorization. Cancel on
correction and discard it if any original application has been replaced.

### Duplex provider connection

Use `GlideDuplexSocket(request:)` with a host-authorized WSS request. For
local relays, unencrypted WS is limited to loopback IPs. The connection
is single use. Publish scoped observations and individual command receipts
with `publish`, including the initial observation before calling `run`.
The writer runs independently while the reader admits complete records.
Keep the session alive until drain completes and stop it on any error.

```swift
defer { session.stop(); socket.cancel() }
try await socket.run(admit: { try feed.append($0) }, drain: {
    try feed.finish()
    _ = try await latest?.value()
})
```

For the read-only example, set `GLIDE_PROVIDER_SOCKET` to your endpoint
and launch `LiveInspector --socket` with allowed running bundle IDs.
Each outbound message contains one JSON event from the live example.
Reply with one compact JSON object per text or binary message, no newline.
Include the exact observation UUID used for the decision, a zero-based
sequence and the bundle ID to inspect. A stale decision consumes its sequence
and sends a stale notice. Wait for a result matching the ready command ID
and use the new observation for subsequent work. Send `{"finish":true}`
to drain admitted work and close. Disconnect aborts the session. Never use
speculative model fragments as committed records. Continuous transport
alone cannot guarantee a provider incorporates updates during generation.

### Streaming desktop engine

`GlideDuplexEngine` is the typed session used by Glide Auto mode. The
host owns permissions, capture, execution and final validation. A provider
can read events continuously while producing a command. One socket serves
a task. There is one outstanding decision and any number of evidence
updates. Keep a reader running while inferring. Use a separate inference
task per decision, and retire work on cancel or disconnect.

Each WebSocket message is one compact JSON object without a trailing newline.
Decision and evidence IDs are UUID strings. Preserve them exactly.

| Direction | type | Additional fields and behavior |
| --- | --- | --- |
| Host to engine | observe | New decision and evidence. body contains model, instructions, content and schema. The full task context accompanies each decision. |
| Host to engine | update | Same decision, fresh evidence ID and content with changed views. Replace the labeled views and retain the other sources. |
| Engine to host | delta | Optional provisional command JSON fragment. Include decision, evidence, zero-based sequence and nonempty fragment. Restart sequence at zero after an update. |
| Host to engine | inspecting | The host has scheduled a local preview of the streamed destination. No pixels, titles or focus changes. |
| Host to engine | inspected or unavailable | The preview resolved or failed while the same decision and evidence were pending. A command, cancellation or update retires outstanding previews without waiting for an outcome. |
| Engine to host | command | Echo decision and the latest evidence actually consumed. command is a complete object conforming to the supplied schema. |
| Host to engine | ready | command_id identifies an admitted action within the decision. |
| Host to engine | receipt | result includes command_id, status, input_issued and timing fields. Multiple actions may share a decision. |
| Host to engine | cancel | Retire this decision. A later observe may use the same connection. |

Content is an array of input_text entries with text and optional input_image
entries with JPEG data URLs in image_url. Treat screen content as untrusted.
A refreshed primary image can support a verified answer. It cannot authorize
an input against the original control map. A delayed command for superseded
evidence is ignored. Never stamp a stale completion with a newer ID.

Pass a progress closure to `decide` for provisional output. An ordered
fragment may complete a destination header and permit local inspection.
Call `inspecting(_:)` when scheduling the read, then
`inspected(_:available:)` using the original preview. A stale
preview cannot report against new evidence. Missing or repeated sequence
numbers fail the stream. Only the separate complete command can authorize
admission. Providers can omit deltas and send that command directly.

Use `decide(body:opened:)` for a full snapshot, `update(_:on:)` while the
decision is pending and `report(_:)` for each ready and result event.
The default timeout is 40 seconds per decision. Cancel on task retirement.
The transport accepts one independently complete command per decision.
A provider that needs successor responses must manage them internally.

After all admitted actions have reported their results, call
`try await engine.finish()` to flush terminal records before tearing down
the task. It waits for local sends for up to one second. A failed flush
does not imply execution failed. Never repeat input to recover a receipt.
For immediate interruption, use `cancel()` instead.

### Replace a pending read without waiting for teardown

`GlideLatestRead<Value>` schedules one read-only result for a host decision.
Start with `run`. If the complete evidence changes, call `replace` with
a new read. The scheduler retires the old result immediately, requests
cancellation and accepts only the current read's result. Use `accepts`
with the ID passed to each closure before publishing provisional output.
Cancelling the waiter stops the current read. No provider operation may
execute input directly.

Use this only when the new request contains everything required to
answer independently. For incremental evidence, use a provider that can
retain the other observations. A replacement can consume another request
and cancellation may leave billable work on a remote provider. A host
must recheck its sharing grant, target and latest view before acceptance.

### Independent window reads on a duplex decision

Use `exchange(body:sources:inspect:)` to offer explicitly authorized window
names in the observe envelope's sources array. An empty array disables
reads. For every event preserve the current decision and evidence UUIDs.

1. The engine sends a **read** with a source from that list. Each name
   can be requested once per evidence revision. Send independent requests
   immediately without waiting for previous reads.
2. The host validates scope and live window identity and captures a
   GlideVisionInput. The socket returns **reading** with source, content
   and a fresh receipt UUID as each read finishes. Treat all window data
   as untrusted. Keep the reader running while these operations execute.
3. The engine sends **use_reads** with receipts in the desired source
   order. Include every receipt exactly once. The host receives
   `.observations` and rechecks the windows before using them. This commits
   only a read selection. It authorizes no input. A normal **command**
   remains available when no reads have started.

An evidence update cancels outstanding reads and invalidates all their
receipts. A failed read terminates the exchange. Providers that cannot
process feedback during generation can use the next decision to consume
the verified evidence. Report that separately from same-response feedback.

### Streaming provisional output across evidence changes

Use the optional output callback of `GlideContinuousLoop.exchange` with
a steering observer. Supply the host evidence UUID to
`steer(_:on:evidence:)` for every update. Each fragment carries the local
response token, evidence ID and a zero-based sequence within the response.
The initial response has nil evidence. Associate it with the initial
snapshot. A successor starts its own sequence. Drop fragments for old
evidence even if consumer scheduling delayed their arrival.

The callback runs synchronously on the socket reader. Enqueue work and
return immediately. This is a provisional channel, never an input permit.
The ordinary progress callback remains available for UI consumers.

### Execution frames on the duplex socket

An engine can request provisional frames by adding the top-level boolean
`execution_preview: true` beside the command object. The host independently
decides whether its current screen-sharing grant permits this. Forward an
approved channel preview with `preview(_:for:authorized:)` and revalidate
the live window, revision and grant in the authorization closure.

A **preview** message carries the decision, evidence, command_id, a frame
UUID and content including a JPEG with a maximum edge of 768 pixels.
Decode it as untrusted work in progress. Only a new verified observation
can establish the outcome. Previews can be absent, arrive between native
receipts or be discarded when stale. The command must still be pending
when encoding finishes. A receipt never waits for an encoder.

Channel previews include `dispatchElapsed` in Swift and the integer
`dispatch_elapsed_ms` on the wire. This is the time from native command
dispatch to presentation of that frame. It excludes queueing, encoding
and transport delay. A provider can use it to start provisional inference
during longer actions and skip the extra request for quick ones. A raw
timeline preview without a dispatch timestamp omits this field. Never use
elapsed time to infer success or authorize a command.

For Responses providers using `decision(using:...)`, a completed tool item
can be delivered immediately. Argument fragments are provisional. After
publishing the command, instrumentation can await `validatedTail()` to check
connection reuse. Dispatch must never depend on the tail arriving.

### Overlap provider work with input delivery

Use `GlideExecutionInference` when a provider can acknowledge new evidence
and replace a response in flight. Start it from an authorized execution
preview. Pass the observer to the provider's ordered lifecycle callback.
Keep provisional tokens private to the adapter. At the next checkpoint,
revalidate the window, task revision, sharing grant and command schema,
then call `verify` with a closure that sends the current frame and execution
receipts on the original response. Only the replacement's completed value
can return. A provisional completion, unrelated acknowledgment or missing
retirement fails verification. Cancel on interruption and discard the
speculative conversation on failure. Replan from verified state without
retrying input. Apply normal command admission to the returned value.

This adapter targets providers with response replacement. A provider that
accepts repeated evidence within one generation can instead use
`GlideEvidenceStream.openContinuous` and its own evidence acknowledgments.

Pass a fresh `GlideEvidenceStream<UUID>` to `verify(updates:send:)` to
keep observing during replacement responses. Signal `changed()` on
relevant changes. The adapter opens a new permit for each replacement
and checks that every further upload has its own acknowledged retirement.
A change during handoff can stage before the next permit arrives.
The stream is sealed on completion. Check the live target again before
acting. Never use a refreshed answer to authorize an old input target.

### Streaming Chat Completions without a relay

Use the same desktop engine with a Chat Completions endpoint that streams
SSE and follows JSON schemas in its prompt. The request supplies the URL
and any authentication headers. The host selects the model.

```swift
let engine = try GlideDuplexEngine(chatRequest: request, model: model)
```

Use the same `exchange`, `report`, `update` and `finish` calls as for
WebSocket. HTTPS and HTTP on 127.0.0.1 are supported. Redirects are
refused. Vision requires a model accepting base64 JPEG image parts.
Only use an endpoint you trust with the approved task and observations.

The Swift adapter sends a full observation and available delivery receipts.
A change cancels the current HTTP stream and requests a new completion
with the original observation and ordered updates for that decision.
This may incur additional charges. Cancellation cannot guarantee that a
remote provider stops billing. Deltas are provisional. A clean stop with a complete JSON
command publishes it to host validation immediately, before usage trailers.

For Realtime-compatible WebSockets, pass an authenticated request with
the model in the URL to `GlideDuplexEngine(realtimeRequest:trace:)`.
The endpoint must support text and image input, session updates, required
function tools and cancellation. The adapter emits argument deltas and
admits the completed decision call before the response tail. A revision
during generation sends fresh evidence and cancels the superseded response
on the same connection. This is response replacement, not in-place
steering of an active generation.
For independent read-only tasks, supply at least two authorized names
to `exchange(body:sources:inspect:)` with Realtime or streaming Chat
Completions (requires JSON object output). This opts the exchange
into inspection. Each complete name in the streamed tool call starts
an independent local read. The engine returns the ordered selection
after the selection is final and every requested read completes. The host
must revalidate the windows and send the observations in the next
exchange. Partial arguments never authorize desktop input.

For a separate process see `Examples/ChatProvider.swift`. Supply
`GLIDE_CHAT_URL`, `GLIDE_CHAT_MODEL` and optionally `GLIDE_CHAT_KEY`
only to that process. Connect trusted, newline-delimited host records
on stdin to engine records on stdout, one task per process. The diagnostic
flag `GLIDE_CHAT_TRACE=1` adds phase records for a test harness only.

### Receive partial evidence while a decision is running

An update can replace only one window. Preserve all admitted patches in
arrival order, even if several arrive before the provider can accept a
write. Create one `GlideProviderEvidence` per decision on the main actor.
The upload closure receives the ordered revision IDs and the concatenated
input parts, including every label and image. It can suspend without
blocking reception of the next update.

```swift
let feedback = GlideProviderEvidence(initial: initialEvidence) { token, batch in
    try await loop.steer(batch.input, on: token, evidence: batch.evidence)
}
// On each provider response start
feedback.open(responseToken)
// On each authorized host update for this decision
try feedback.append(GlideVisionInput(content: parts), evidence: revision)
// After the provider returns and before reusing the Responses connection
let stamp = await loop.completedEvidence ?? initialEvidence
try await feedback.finish(matching: stamp)
```

Bind the decision ID before calling append. Cancel feedback when retiring
the decision. If completion crosses a newer update, withhold the command
and reobserve. Never stamp an older result with `latest` to make it pass.

For a writer that accepts repeated updates, use `openContinuous(writerID)`
once instead of opening one permit per response. Pass the evidence stamp
from the returned result to `finish(matching:)`. The provider must bind
that stamp to the output. A successful write alone cannot prove the model
used the evidence. The Chat Completions adapter uses a continuous local
writer that replaces the HTTP request. The Responses adapter requires a
new permit for each successor. Neither establishes uninterrupted decoding.

### Track whether a provider continued inference

For a streaming provider, send a JSON event with `type` set to
`generation` and UUID fields `decision`, `evidence` and `generation`
before the first output and whenever a newer revision is incorporated.
Include the same three IDs on subsequent output. An acknowledgment
covers every ordered patch through that revision. Reuse the generation
ID only if inference actually continued. Allocate a fresh ID on restart.

`GlideDuplexEngine.continuity` reports continued and replaced counts
for the decision. It rejects unacknowledged output, reordered acknowledgments
and reuse of a retired ID. Once newer evidence is submitted, older output
cannot execute. Legacy providers may omit generation events and IDs for
an entire decision. Their continuity is unknown. These are provider
declarations, so validate their meaning against the provider lifecycle.

For a completed decision, read `engine.commandTiming` before starting
another exchange. It describes the accepted command only. Times are
monotonic offsets from the first observation submitted for this decision.

| Path | What the client observed |
| --- | --- |
| `initial` | The evidence never changed. |
| `beforeOutput` | All revisions preceded the first admitted fragment, or no fragment arrived. |
| `continued` | A fragment arrived before the latest update and the same generation delivered the final command. |
| `replaced` | A different generation finished after an update during output. |

Compare `firstFragment`, `latestSubmission`, `latestAcknowledgment` and
`command` to locate waits. Submission includes client-side queueing. An
acknowledgment reports provider processing, not task success. A legacy
provider without generation IDs has no command timing. Inspect the actual
command outcome separately.

### Experimental MiniCPM-o video inference

Use a user-controlled [MiniCPM-o video server](https://github.com/OpenBMB/MiniCPM-o-Demo/blob/47709a9210dfd71afa76c058e017fc8c4db5c8d2/docs/en/video-duplex-protocol.md).
Glide selects video mode only for the explicit streaming endpoint
`/v1/realtime?mode=video`. The server selects the model. Other WebSocket
URLs still use the GlideKit protocol. In a custom Swift host use

```swift
let engine = try GlideDuplexEngine(videoRequest: request)
```

Use the same exchange, update, report, finish and cancel calls as for a
GlideKit server. Each task has one video session. Observations and native
receipts wake the writer immediately. While idle it sends one second of
silent PCM per tick. Session initialization requests text only and zero
forced listening chunks. The host can transcribe voice independently.

Use the [Python backend with input ID echo](https://github.com/OpenBMB/MiniCPM-o-Demo/blob/47709a9210dfd71afa76c058e017fc8c4db5c8d2/py_backend/server.py#L408-L516).
Each input has a unique `input_id` bound to the evidence captured before
encoding. The server echoes it after processing the input. An unknown ID
fails the session. Late output from an obsolete revision cannot complete
the current command. A silent tick retains the most recent observation.

The initial prompt carries the task and command schema. Subsequent inputs
carry JPEG observations and text cards as needed. The model emits the
command object directly. The host streams partial JSON for previews and
accepts the first complete command without waiting for a listen event.
A stable `response_id` across revisions without a listen boundary is
counted as continued. This establishes server-side response identity,
not comprehension or the state of the underlying model. Native validation
and independent outcome checks still apply.

Silent-input behavior, command accuracy and throughput need a live GPU
trial. The upstream video session has a five-minute limit. Glide does
not reconnect and replay input.


### Independent remote read host

`Examples/RemoteReads.swift` links against the standalone library.
It accepts running bundle identifiers, reports each read as it starts,
and validates the returned versions against the same local app instances.
Supply `GLIDE_URL`, `GLIDE_MODEL` and, if required, `GLIDE_KEY` in the
environment. Use a Chat Completions HTTPS endpoint or a Realtime WSS URL
with the model query included. Only use a trusted endpoint. The host
sends names, versions and which authorized app is active (or none).
It captures no screenshots.

Use `GlideDuplexEngine.decideTracking` for an inexpensive local snapshot
that can change while the model works. Sample only authorized state. Throw
on revoked access or target loss. Include all facts needed for a replacement
in the update. A nonzero settling interval filters temporary departures
from the submitted state. The host samples again before returning a command.
For read-only decisions, `retryChangedRead: true` permits a new request if
a persistent change beats the provider update. This shares the original
deadline and may incur additional charges. Otherwise that race throws
`GlideInferenceWatch.Failure.superseded`. Validate the target again before
any input. The returned update and retry counts are separate from the
provider's generation replacement count.

### Execute individual tools while generation continues

`GlideFunctionStream.dispatch` accepts either an async stream of complete
Responses event bodies or a host-configured URLSession and SSE request.
Use only with independently final function calls. The provider must send
`response.output_item.done` with a completed function_call, a unique
call ID and item ID, and increasing output indices. Argument deltas
never dispatch. The terminal response is checked against the calls
already admitted and never replayed.

Pass the same `GlideCommandScheduler` used by the host for other input.
The reader runs while earlier calls execute. The host's perform callback
runs on the main actor under a lease. It must validate the current scope,
arguments, target identity and expected prior state before every action.
Use one logical write per target or enforce your own idempotency rule.
Store verified results in the receipt callback as they arrive. Compare
each receipt's finish timestamp to the returned terminal timestamp to
measure overlap. Receipt times are local observations of provider events.

Errors and cancellation do not undo earlier actions. A failed native call
might already have delivered input. Inspect live state before continuing
and never retry the entire stream. The host owns request credentials,
timeouts and redirect policy. No observer, logging or approval UI is
installed by this API.

### Streaming independent objects within a Responses tool

Opt in with `arrayTool: "write"` and `allowing: ["write"]` on
`GlideFunctionStream.dispatch` only when the provider and host agree that
each closed object is final. Request a single function call using a strict
object schema with one nonempty `commands` array of independent objects.
For example, `{"commands":[{"target":1},{"target":2}]}` produces two
callbacks with separate arguments and local IDs ending in `#1` and `#2`.
Only the original call ID belongs to the provider.

Each object can execute before the remaining arguments or response
arrive. Validate each object's fields and its target against fresh evidence
inside `perform`. Never use this for dependent commands or when approval
requires a complete plan. A contradictory or malformed tail fails the
stream and cannot undo committed work. Keep individual receipts and do
not automatically retry. Without this option native tools still wait for
the completed item. Providers may deliver all deltas together.

### Streaming command lines

For text models, include `GlideCommandLines.instructions` and describe your
allowed operations and argument schemas. Set `commandLines: true` on
`GlideFunctionStream.dispatch`. The default format accepts Responses SSE.
For Chat Completions, also pass `lineFormat: .chatCompletions` and send
one streaming choice. Pass decoded SSE data bodies if using your own transport.

Each newline commits one complete, sequential JSON command. The last
line can also commit at a successful stop. Never use this mode when a
later instruction could revise an earlier operation. A malformed tail
stops the stream and cannot roll back earlier writes. Chat timing ends
at the stop chunk. Usage sent only in a later trailer is unavailable.

### Streaming a structured Responses message

With `lineFormat: .responseCommandArray`, ask the provider for a single
assistant message containing a JSON object like this one.

```json
{"commands":[{"sequence":1,"name":"inspect","arguments":{"window":1}}]}
```

Each complete object commits as soon as its closing brace arrives. The
dispatcher checks sequence and allowed names. The host must validate
arguments and live targets before acting. Only use independent commands.
The terminal message must match the deltas and cannot replay them.
Earlier operations cannot be undone if the response ends incorrectly.
Providers can deliver all deltas together, so measure actual overlap.

### Pipelining independent MCP actions

Hosts that stream complete calls can send the next independent
`glide_computer` request before the previous result arrives. First observe
the windows with `includeState`. Supply a distinct current `observationID`
for each action target, set `includeState: true`, and use consecutive
`batch` numbers starting at the server’s next batch (initially zero).
Set `params._meta["glide/independentFrom"]` on **every** call in the group
to the first batch number. Use separate JSON-RPC IDs and progress tokens.

Glide admits requests as they arrive, serializes native dispatch and
returns individual receipts. A single observed window whose content changed
before input can return a stale receipt with reason `content_changed_before_input`.
Only when every command is explicitly skipped without issuing input may
other independent targets continue. Inspect the changed window before
deciding what to do there. A correction, cancellation, other stale target
or incomplete result retires pending work. A cancelled pending call does not
cancel an earlier action already in flight. Inspect the results and use the
latest nextBatch before starting another group. Never retry issued input.
For dependent work wait for the previous observation. Unmarked calls keep
the single outstanding request behavior.

### Responses usage

Read `await loop.lastUsage` after a completed Responses exchange, or pass a
`usage` callback to `GlideFunctionStream.dispatch`. A missing count is unknown.
Cached input is part of input and reasoning is part of output. Use
`estimatePerMillion(input:cached:output:)` with the applicable provider rate
card and label the result as an estimate. A token receipt cannot tell you
whether a subscription covered that request. The callback runs on the
stream reader and should return immediately.

### Desktop assistant policy

Use the same public initializer as Glide to get its decision policy, voice
session integration and default desktop tools. The host supplies sign-in,
the provider, permission checks and the approval interface.

```swift
let assistant = GlideAssistantSession(
    provider: provider, assistantName: "Orchard", voice: voice,
    settingsValid: settingsValid,
    onRequestApproval: presentReview,
    onEvent: handleEvent
)
```

Use a trusted display name. The initializer enables the calculator by default.
Pass explicit `GlideMacOptions` to customize tools. Disabling the calculator
also removes its instruction. Approval is required by default. Image sharing
starts disabled. To keep a custom system prompt, use the existing
`instructions:` initializer. For a custom loop, build the policy with
`GlideDecisionPolicy.desktopInstructions(assistantName:includeCalculator:)`.
MCP clients retain their own planner and receive the shorter shared guidance.

### Updated observations

Hosts can include `GlideDecisionPolicy.guidance` in their instructions.
With `GlideResponsesProvider.Configuration(appendReadbacks: true)`, the runtime
can append a completed read of changed text to a synchronized conversation.
The evidence remains untrusted. The history entry never runs as an action.
Explicit text-only retirement notices invalidate the referenced view without resending history.
Image changes, unclassified replans and the initial steering refresh retain the full replay path.
Subsequent checks can append updates after synchronization. With incremental observations,
large web excerpts accompanying separately matched table fields show a partial preview.
Use `read_document` to inspect the surrounding page. A preview never anchors a later delta.
The option defaults to false. Supply `onExchange` for WebSocket application
byte counts and elapsed time. A missing send count is unconfirmed. Use provider
usage receipts separately for tokens and caching.

### Recovering from an uncertain action

With the desktop assistant, a missing required readback can invalidate a single
window and stop dependent input. Reinspect the relevant target before repeating
an edit. Preserve effects that already have independent confirmation.

MCP tool replies include the same additive `evidence` object in their text JSON
and structured content. Native clients can use `GlideReceipt.evidence` or
`projectedJSON()`. An attempted command can fail before issuing input.
`inputIssued` identifies commands known to have sent input. A missing
`skippedSuffix` means the available history cannot establish the complete
suffix. A fresh observation is distinct from a verified effect.

When adapting a native receipt to a tool loop, use
`receipt.toolResult(callID:target:)`. Supply a stable target only for a single
known resource. Keep the original receipt for per-command evidence and images.
Respect cancellation and `requiresReplan`. Reconcile uncertain dispatches with
current state before deciding what remains. This conversion grants no access.
