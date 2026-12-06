# Device adapter contract — future H10, R&D wearable, Vive, existing Reflex recordings

The core module defines `ValidationCaptureSource`. Each live adapter exposes a `SourceDescriptor`, `start(completion:)` and `stop(completion:)`, returning a `CaptureResult` composed of a `RawStream`, `QualityEvent`s and start context. **The interface is intentionally simple and can be expanded to multi-stream devices in M2; avoid finalizing multi-stream API from the single-camera example.**

All analysis consumes canonical `ValidationSession` data, not AVFoundation frames, Polar SDK models or BLE callbacks. Separate kinds of observations:

- `RawStream`: samples with source-clock times and original values.
- `VendorIntervals`: RR/IBI **values**, with optional *actual* beat times only if provided by hardware; notification reception cannot be treated as beat time.
- `DerivedBeats`: analysis-generated events referencing a raw stream and a versioned detection method.
- `ClockMapping`: optional offset/scale and uncertainty derived from markers or documented calibration.
- `QualityEvent`: missed samples, timestamp discontinuities, sensor changes, reconnection, gain/exposure changes and acquisition interruptions.

For H10, we must support **ECG + native RR + optional accelerometer** concurrently, so the M2 adapter will produce multiple streams from one source (and separate vendor RR). The camera adapter in M1 only produces one RGB-intensity stream. Do not feed native RR to v1.1 `BeatMatcher` until its beat index correspondence/timing is independently established.

For Vive/rings, require raw PPG sample counters, per-packet device timestamps, quality/gain/LED changes, firmware identifiers and per-beat timestamps where actually available. Missing fields must be visibly missing, not reconstructed without provenance.

For **Reflex iPhone app import**, the lowest-friction path is an internal "Export to Validator" action on recording details: export a consented session file with original timebase, sample rate, firmware, interval data and quality metadata, then use iOS Files/share sheet to open it. An App Group is a later convenience but requires matching entitlements. Do not assume the validator can read another app's sandbox. The currently deployed Reflex app and any newer Reflex iOS app codebase may not share the same storage format; verify first.

The comparison/analysis module can later incorporate Claude's `BeatMatcher.swift` (already compiled and golden-tested in M0), plus ECG/PPG detectors. It must report correspondence verdict and unmatched beats separately from matched-interval MAE. Do not tune matching windows using the reported errors.
