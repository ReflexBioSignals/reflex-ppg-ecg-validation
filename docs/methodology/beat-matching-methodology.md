# Beat matching and synchronisation methodology (decided 2026-10-25)

Source: technical review of Reflex Signal Validation v0.3. Reference code: reflex-beatmatch v1.1 (Python canonical, Swift `BeatMatcher` replays 20 golden vectors).

## Core points
- IBI accuracy needs correct beat correspondence, not ms-level clock sync. A constant offset cancels; 40 ppm drift is about 0.04 ms per IBI.
- Off-by-one pairing looks plausible: at rest, 100% of beats still match and MAE only rises from 5.7 to 9.8–22 ms. Paced breathing at 6/min makes misalignment obvious.
- Clock sync: log host arrival time for every H10/ring packet; fit the lower envelope (offset + drift); confirm with a 3-tap marker (H10 ACC + iPhone CoreMotion) at start and end.

## Matching rules
1. Match on event times only, with a coarse lag from the delay histogram, then a tracked lag and ±150 ms tolerance fixed in config.
2. Never tune tolerance or windows against MAE. Every report includes an 80/150/250 ms tolerance table.
3. Three layers, always reported together: detection (Se/PPV in the overlap), matched intervals (+ skill vs a mean-of-previous-5-RR baseline), and as-delivered per reference interval (gaps over 3× median RR = missing time).
4. Correspondence check: 90-beat windows, shifts ±12, robust SD of PPI[i+s] − RR[i]. Pass ≥ 1.2; index_error < 1/1.5. Failures are reported as sync failures, never dropped.
5. White PAT residual: quote only from paced-breathing segments.

## Vive requirements before testing
Per-beat ring timestamps with sequence numbers; raw PPG with sample counter and timestamp; ring timestamp in every packet; LED/gain changes logged; firmware and algorithm version in every session.
