# Camera acquisition: findings and decisions (M0/M1 review, 2026-10-25)

## Findings on M1 as delivered
- Doesn't compile: `SessionLibrary.init` calls the mutating `setResourceValues` on a `let` URL.
- Auto-Lock ends every resting recording: the idle timer is never disabled, and backgrounding stops capture.
- Exposure, white balance and focus are never locked; the 60 fps setting is likely ineffective; only 1 pixel in 16 of a 40% ROI is read.
- Every recording is labelled "5-min seated spontaneous"; recordings under 31 frames are discarded.

## What limits beat timing (simulation, camera_timing.py)
- Noise, not frame rate. With interpolation, sampling alone limits timing to < 1 ms at 30 fps.
- Constant per-frame noise: SNR 20 gives 4.6 ms at 30 fps and 3.4 ms at 60 fps. Photon-limited noise: ~4.6–5.1 ms at any fps.
- The resting-HRV target (≤ 3.7 ms per beat) needs SNR ≈ 20+. Levers: average more pixels, torch level, locked exposure.
- Screening SNR (`OpticalQuality.estimateSNR`) is within about ±20% for SNR 5–40.

## Decisions / proposals
- Schema v3 before M2: per-source `ClockID`, `ChannelSpec` with units, `TransportRecord`, `Marker`, `ClockObservation`, multi-stream `CaptureResult`, async capture protocol.
- M1 test matrix per tester: fps {30, 60, 120} × torch {0.1, 0.2, 0.3}, 2 min each. Choose the highest SNR with no clipping or heat, then freeze it for M2.
- Proposed M1 pass criteria:
    - Achieved fps within 1% of configured; interval CV < 2%; undelivered frames < 0.5%.
    - Exposure and ISO constant after lock.
    - SNR ≥ 20; red clipping < 5%.
- Use M1 recordings for acquisition QA only. Develop the detector on M2 paired data, keeping a development split apart from the test split.
