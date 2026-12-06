# M1 — Physical iPhone test checklist (engineering sign-off, not clinical validation)

## Setup

- Record device model / iOS build; app build SHA; requested FPS, actual configured FPS.
- Use a consenting internal tester; no identifying text in source IDs.
- Start with 30 fps and gentle finger contact; stop if torch/camera is uncomfortable or phone warms unusually.
- Test at most 5 minutes per session initially; include 30 seconds without finger, then finger-over-camera, to assess baseline and clipping behavior (not HRV).

## Required checks

1. Permissions denied/regranted: informative failure, no crash.
2. Preview shows changing red intensity; with finger over lens, inspect visually for a plausible pulsatile trace. This is not evidence of peak accuracy.
3. 30 fps and 60 fps requests: correct configured rate, failure/fallback clearly visible, never assume a requested rate was achieved.
4. Save a session. Re-open through the app and an external JSON inspection: confirm `schemaVersion=2`, sample count, first/last PTS, RGB channels, frame duration (when supplied), clipping fraction and quality events survive serialization.
5. Verify monotonic PTS and spacing distribution; quantify effective median frame cadence and gaps separately from configured FPS. At least one user-induced interruption (backgrounding or phone call) should retain a partial recording.
6. Force red-channel clipping/high illumination; ensure clipping fraction rises. Observe dark/covered lens and note whether signal remains usable. No false user-facing "good HRV" status.
7. Switch between recordings: the previous file must remain unchanged. Import an exported v2 JSON from Files, verify no double timestamps/data loss.
8. Verify torch switches off on stop, backgrounding, serious thermal notification and session failure.
9. Check chart performance/battery/heat during a full 5-minute record on target iPhone models.
10. Confirm file protection while locked and no automatic transfer to cloud or other apps.

**M1 acceptance:** multiple 5-minute recordings can be captured, exported, imported and inspected, retaining original timestamps and per-frame observations with visible quality limitations. A clean pulsatile optical trace should be demonstrable under at least one controlled test. Failed recordings must be retained as failures, not excluded from outcome tracking. No claim of validated IBI accuracy before the H10 paired protocol (M2–M4).

## Known limitations to verify in Xcode / on device

This source was syntax-parsed on Linux but not compiled against iOS frameworks. The correct AVFoundation camera configuration/torch/preview and app lifecycle must be verified in Xcode. There is no physical device access in this environment, so all capture behavior, actual exposure mapping, PPG waveform quality and battery/thermal handling remain unproven.
