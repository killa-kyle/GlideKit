# Execution and observation

A runtime shares one execution state across its actions. Use a stable target identifier for each window or display.

1. Stamp an observation at acquisition with `runtime.state.stamp(target:)`. Preserve its original capture time through asynchronous work.
2. After processing, call `runtime.state.admit(_:)`. Drop stale frames. Provisional frames can guide steering while input is pending. Only current frames are candidates for checking the outcome.
3. For a published observation, recheck `admission(of:)` on the session after suspension and before using the result. A frame can lose authority while a model is generating.
4. Verify the intended effect in the new evidence. Freshness alone cannot establish success.

The execution phase moves from idle to executing to awaitingCapture. A current observation returns it to idle. Steering advances the revision and invalidates older samples. Pending and terminal counts include commands skipped after interruption.

For media capture use a separate GlidePictureFence per source. Reserve before encoding and commit before delivery. Keep media timestamps and ContinuousClock instants in their respective clock domains.
