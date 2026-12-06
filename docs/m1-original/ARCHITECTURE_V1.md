# Reflex Phone-Camera IBI Validation — Modular Architecture v1.0

**Date:** 25 October 2026  
**Status:** Design proposal for implementation and code review; not a claim of completed, validated software.  
**Starting assets:** Reflex Signal Validation Swift v0.3, Claude's `reflex-beatmatch` v1.1 Python/Swift and its golden vectors, and the Reflex iOS app modular architecture.

## 1. Purpose and boundaries

Build an iPhone research/engineering app that records fingertip PPG with the rear camera **at the same time** as Polar H10 ECG and native RR. Determine whether camera-derived pulse intervals provide sufficiently accurate beat timing and HRV for **specified** Reflex uses. Save everything required for blind, repeatable reanalysis. Subsequently add the existing Reflex R&D wearable, Vive ring and imported Reflex app recordings as interchangeable sources.

The H10 is a **practical reference**, not infallible ground truth. Independently review H10 ECG beats and check native-RR correspondence. ECG RR and peripheral pulse-to-pulse interval (PPI/IBI) may differ physiologically through beat-to-beat pulse-arrival-time changes. Report those distinctions.

**MVP non-goals:** diagnosis, regulatory/clinical-grade claims, ring integration, cloud search, background all-day capture, fully automated individual PAT estimation, and replacing production Reflex HRV processing.

## 2. Design decisions

1. Keep the **validation harness as a standalone development-only iPhone app**, initially. It can be shipped via internal development/TestFlight after standard security review. Do not disturb live consumer recording functionality.
2. Implement **one standardized session contract**. A source adapter may be live acquisition, cached session import, or future cloud download. The rest of the system sees streams and metadata, not device SDK objects.
3. Treat **raw signal, derived events, vendor intervals, and analysis reports as distinct versioned records**. Never fabricate an ECG event timestamp from a native RR notification's arrival time.
4. Capture actual `CMSampleBuffer` presentation timestamps, dropped-frame events, clipping/saturation, camera configuration, and real frame durations. Nominal FPS is metadata only.
5. Store the Polar ECG sensor's sample/device timestamps and packet-arrival **host monotonic timestamps separately**. Do not treat BLE packet receipt time as sample acquisition time. Preserve packet grouping and sample order.
6. Integrate Claude's v1.1 matcher as the **provisional** matcher. Freeze its settings per analysis; require correspondence verdict, tolerance sensitivity, detection and delivered-coverage metrics before interpreting matched MAE.
7. An absent or uncertain clock mapping is a **visible limitation**, not a reason to invent precision. Start-time coincidence alone is insufficient. Coarse physiological pattern alignment may identify beats; external calibration evidence (e.g. synchronized motion/tap sequence recorded by H10 accelerometer and phone motion sensor) should independently verify it.
8. Prefer two or three Swift packages/targets and explicit protocols over a runtime plugin system. Future adapters can be added as compile-time components without editing the analysis core.

## 3. Layered source tree

```
ReflexValidation/
  Packages/
    ValidationCore/                # Pure Swift; Foundation only
      Domain/                      # Typed stream/session/clock/quality data contracts
      SignalProcessing/            # ECG R-peaks; camera-PPG pulse peaks (versioned)
      Synchronization/             # Clock mapping, evidence, uncertainty
      BeatMatching/                # Claude v1.1 matcher + golden vectors
      Metrics/                     # All-interval and valid-interval results; HRV comparison
      Reports/                     # Immutable analysis report, method/config hashes
      Tests/                       # Golden, adversarial, clinical-like synthetic fixtures
    ValidationAcquisition/         # iOS frameworks; depends on ValidationCore
      Sources/PhoneCamera/         # AVFoundation, torch/exposure/ROI, frame PTS
      Sources/PolarH10/            # Polar SDK streaming ECG + native RR + optional ACC
      Importers/ReflexSession/     # Standalone files and explicit Reflex export contract
      SessionRecorder/            # Session coordination, durable writes and interruptions
      Tests/                       # Mock sources, lost frames, BLE interruptions
  iOSApp/                          # SwiftUI research user interface
    StartTest/ LiveSignals/ Quality/ Compare/ Review/ Export/
  analysis-python/                 # Canonical reference and reproducible analysis notebooks
  fixtures/                        # Annotated samples, golden vectors, synthetic edge cases
```

**Dependency direction:** `iOSApp -> ValidationAcquisition -> ValidationCore`. SwiftUI, CoreBluetooth, PolarBleSdk and AVFoundation **must not** leak into `ValidationCore`.

## 4. Data contracts

Introduce the following *semantic* contracts before further code development. Preserve or migrate existing v0.3 fields; version all format changes.

- **SourceDescriptor** — `sourceID`, model, source type (ECG / optical / imported), serial pseudonym, hardware/firmware/algorithm versions, supported channels, optical site and capability flags.
- **RawSignalStream** — stream ID, channel kind, units, original sample values, original device/sample timestamps or counters, source clock domain, frame/packet sequence and gaps. Acquisition timestamps and packet-receive timestamps use separate fields.
- **DerivedBeatSeries** — detected beat event times (with clock domain), method and parameters, beat confidence, flags and provenance to the original raw stream.
- **VendorIntervalSeries** — ordered interval values and native sequence/quality metadata, with **optional** actual beat-event time only if supplied. Ordinal position is not falsely represented as time.
- **ClockMapping** — source clock -> session monotonic clock (`offset`, `scale`, uncertainty), method, supporting marker IDs and residual diagnostics. Unavailable calibration is explicitly represented.
- **ProtocolRecord** — resting vs paced breathing, start/end, posture, paced breathing rate, operator, device placement, camera FPS target/settings and interruptions.
- **AnalysisReport** — immutable input hashes, software/version IDs, configuration, beat matching verdict, tolerance table, all metrics and exclusions, warnings and confidence intervals where computed.

For the MVP, use a JSON manifest with compressed/binary arrays or chunk files for larger raw signals; v0.3 JSON remains a migration/import format. In a five-minute prototype, JSON arrays may be acceptable, but avoid loading hours of waveforms into a single in-memory JSON file. Encrypt local records using iOS file protection, require explicit export, and support deletion/retention controls.

## 5. Source adapter boundary

A source publishes timestamped data and events; it does not calculate reference-vs-candidate accuracy. Make sources independent of the camera and H10. A representative API sketch (not production Swift):

```swift
protocol ValidationCaptureSource: Sendable {
    var descriptor: SourceDescriptor { get }
    func prepare() async throws
    func start() async throws -> AsyncThrowingStream<CaptureEvent, Error>
    func stop() async
}

// CaptureEvent: started, rawSampleBatch, vendorIntervals,
// devicePacketTiming, qualityEvent, droppedFrames, disconnected, ended.
```

The same `ValidationSession` importer contract can be used for previously exported Reflex recordings; import is not a live `CaptureSource`. Both routes produce identical canonical streams for processing.

Future plug-ins:

- `PhoneCameraSource`: capture PPG mean/robust-ROI color channels with actual frame PTS, exposure/torch metadata, clipping, motion/finger-contact quality.
- `PolarH10Source`: ECG (130 Hz where supported), native RR, relevant contact state, host packet receipt times, device timestamps and optional accelerometer marker data. Pin the current Polar SDK: newer iOS versions expose `AsyncThrowingStream` for `startEcgStreaming` and `startHrStreaming`; do not silently rely on outdated RxSwift signatures.
- `ReflexRAndDWearableSource`: eventually implements the contract; may support imported sessions before direct Bluetooth capture.
- `ViveRingSource`: eventually implements the contract and preserves raw PPG, native IBI, counters/timestamps, LED/gain change history and firmware version.

## 6. Signal processing and synchronization

### ECG
- Detect electrical R peaks using a versioned ECG algorithm; preserve raw ECG.
- Check native Polar RR intervals against R-peak RR with sequence-aware matching and independent ECG annotation where possible.
- Track ECG dropouts, contact and ambiguous beats; do not treat ectopy or irregular rhythms as normal NN intervals.

### Camera PPG
- Compute a compact optical time series per **actual** camera frame. Do not retain raw video by default; recording video for selected debugging requires separate explicit consent.
- Configure stable resolution, FPS, exposure/white balance/torch where supported and safe; measure clipping, signal amplitude and dropped frames.
- Evaluate candidate optical landmarks (pulse maximum vs foot) and interpolation, separately versioned. Avoid treating sub-frame interpolation as proof of sub-frame precision.
- Compute pulse-to-pulse intervals without filling missing beats invisibly.

### Clock and beat correspondence
- Maintain each stream in its native clock; compute an evidence-supported mapping into a session monotonic timeline.
- Use initial multi-tap motion marker + end marker where practical, aligned from H10 ACC and iPhone motion sensors, to anchor relative timing. Treat failed markers as failed/inconclusive evidence.
- Apply v1.1 event-based beat matcher with fixed pre-registered tolerance. Detect and report off-by-one and ambiguous matching. Correspondence failure is reported rather than dropped.
- Do not optimise synchronization or acceptance thresholds to improve the final interval MAE. Consider exploratory and held-out evaluation windows.

## 7. Reports: never publish a single 'accuracy' number

Report three simultaneous layers:

1. **Detection/coverage:** reference beats, camera beats, sensitivity, PPV, matched fraction, recording overlap, dropped frames, valid usable seconds, acquisition gaps, correspondence success/fail/inconclusive.
2. **Interval agreement:** MAE, RMSE, signed bias, median and 95th-percentile absolute errors on verified consecutive-beat pairs; also *as-delivered per reference interval* coverage and failures. Include the required v1.1 tolerance-sensitivity table (80/150/250 ms).
3. **Downstream metric agreement:** mean HR, RMSSD, SDNN, paired metric error, Bland–Altman limits of agreement, with explicit NN filtering policy and signal-quality gating. Report both valid-only and intention-to-measure/coverage performance.

Use predeclared applicability criteria *per feature*. Passing mean HR is not equivalent to passing RMSSD. No numerical performance targets should be set retrospectively using the study's results. Reference H10 native RR should be compared to independently detected/annotated ECG rather than taken as independent ground truth.

## 8. Minimal iPhone user journey

1. Select **New camera validation**.
2. Pair H10 and verify live ECG/native RR; position finger over camera; show optical quality and clipping indicators.
3. Choose a standard protocol (first: 5-minute stationary spontaneous breathing; second: separate guided breathing run). Record camera + H10 simultaneously. Make a brief timing marker protocol optional during early testing, recommended when correspondence is ambiguous; mark its use.
4. Capture session and metadata durably; on interruption save partial streams and quality warnings.
5. Run ECG and camera beat detectors. Show waveforms and marked R-peaks/pulse landmarks, manually inspectable without changing raw data.
6. Verify beat correspondence and timing evidence; calculate metrics with fixed configuration.
7. Show **Overall / Beat errors / HRV / Quality & missing data**; export immutable report and versioned session.
8. Open existing Reflex session using Files or a developer-only **Export to Validator** action in Reflex. Cloud browsing only after backend API and permissions are reviewed.

## 9. Implementation milestones / release gates

| Milestone | Implement | Acceptance |
|---|---|---|
| M0 — Freeze contracts | Versioned data/quality/clock contracts; adapter protocols; migrate v0.3 matcher; remove old UI invocation | Swift/Python golden vectors pass; app invokes v1.1; no timestamps fabricated from ordinals |
| M1 — Camera-only recorder | AVFoundation frame timestamps and raw optical series; clipping, dropped-frame and interruption logging; file save/reopen | Real iPhone captures repeatable visible pulsatile waveform; raw sample counts and timestamps survive reload; no frame-rate assumption |
| M2 — H10 + camera live | Current Polar SDK; simultaneous ECG, RR, camera with durable writer; optional ACC/CoreMotion markers | Full 5-minute acquisition on physical iPhone, both waveforms and native RR present, observed losses surfaced |
| M3 — Detection and correspondence | ECG and PPG algorithms, calibration evidence, versioned v1.1 matcher and explicit failure states | Annotated examples and adversarial off-by-one/low-HRV/dropout tests; no hidden pair editing; ambiguous pairing flagged |
| M4 — Accuracy reports | All three reporting layers, predeclared assessment rules, inspectable traces and export | Same input+versions generates byte-equivalent report content (ignoring export-time metadata); report preserves failures |
| M5 — Reflex integration | Developer-only Export to Validator, portable import, optional App Group; later authenticated cloud adapter | An existing Reflex recording imports without losing timing/provenance; files are deleted/retained under documented policy |
| M6 — Future sources | R&D wearable, Vive and other adapters | Add source and its own tests without edits to matcher/metrics; same validation report format |

**First short build scope:** M0 + M1. Deliver a reliable camera waveform recording saved to a re-importable file, with no premature accuracy claims. M2 is the first paired human experiment.

## 10. Code-review focus for Claude / developers

1. Check the live Reflex iOS app modules before proposing changes. Its README says `ReflexCore`, `ReflexSignal`, `ReflexData` layering; the live app may differ.
2. Check current camera setup and `CMSampleBuffer` timestamp interpretation, especially exposure timing, frame discontinuity and dropped-frame delegate behavior.
3. Verify up-to-date Polar SDK async APIs, ECG timestamps/units and native RR packet semantics.
4. Do not confuse stream arrival, optical pulse-event time and ECG R-event time. Avoid treating a fixed 250 ms ECG-to-finger delay as a calibrated absolute value.
5. Verify that old v0.3 UI comparator has been replaced with v1.1 matcher.
6. Preserve unsynchronized/missing/low-quality cases in study denominators; pre-register exclusion and acceptance policies.
7. Ensure test reports quantify uncertainties; avoid claiming clinical validation from synthetic tests or a single subject.

## References

- Claude: `beat-matching-methodology.md`, `reflex-beatmatch-v1.1.zip` (25 Oct 2026).
- Reflex Signal Validation v0.3 README and source.
- Polar iOS API: https://polarofficial.github.io/polar-ble-sdk/polar-sdk-ios/Protocols/PolarOnlineStreamingApi.html
- Polar SDK 8.x iOS migration: https://github.com/polarofficial/polar-ble-sdk/blob/master/documentation/MigrationGuide8.0.0-iOS.md
- Apple frame drop documentation: https://developer.apple.com/documentation/avfoundation/avcapturevideodataoutputsamplebufferdelegate/captureoutput%28_%3Adiddrop%3Afrom%3A%29
- Apple App Groups: https://developer.apple.com/documentation/xcode/configuring-app-groups
